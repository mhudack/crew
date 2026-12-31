import CrewKit
import CTinyASR
import Darwin
import Foundation
import zlib

/// GCD parallel_for callback matching `tinyasr_parallel_for` for Apple Silicon
/// performance cores (recommended by `tinyasr.h`).
private func tinyAsrGcdParallelFor(
    _ user: UnsafeMutableRawPointer?,
    _ n: Int,
    _ task: tinyasr_task?,
    _ ctx: UnsafeMutableRawPointer?
) {
    guard let task, n > 0 else { return }
    DispatchQueue.concurrentPerform(iterations: n) { idx in
        task(ctx, idx)
    }
}

private func applePerfCoreCount() -> UInt32 {
    var cores: UInt32 = 0
    var size = MemoryLayout<UInt32>.size
    if sysctlbyname("hw.perflevel0.physicalcpu", &cores, &size, nil, 0) == 0, cores > 0 {
        return min(cores, 4)
    }
    return UInt32(max(1, min(ProcessInfo.processInfo.activeProcessorCount, 4)))
}

/// On-device TinyASR recognizer for Crew iOS.
/// Downloads and caches the ~32–38 MiB INT4 Zipformer language pack + ~2 MiB
/// Silero VAD on first use, and runs all inference on a dedicated `.userInitiated`
/// serial queue so the UI and audio tap never block.
final class TinyAsrRecognizer: SpeechRecognizer, @unchecked Sendable {
    private let worker = DispatchQueue(label: "com.hudack.crew.tinyasr", qos: .userInitiated)
    private let cacheDir: URL
    private let baseURL: String

    private var models: OpaquePointer?
    private var loadedAsrPath: String?
    private var loadedVadPath: String?
    private var session: OpaquePointer?

    private var generation = 0
    private var active = false
    private var downloadTask: Task<Void, Never>?

    private var onReady: (() -> Void)?
    private var onPartial: ((String) -> Void)?
    private var onCommit: ((String) -> Void)?
    private var onEndOfUtterance: ((Double) -> Void)?
    private var onStatus: ((String) -> Void)?
    private var onError: ((String) -> Void)?

    init(cacheDir: URL? = nil, baseURL: String = TinyAsrModels.defaultBaseURL) {
        if let cacheDir {
            self.cacheDir = cacheDir
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            self.cacheDir = caches.appendingPathComponent("tinyasr", isDirectory: true)
        }
        self.baseURL = baseURL.hasSuffix("/") ? baseURL : baseURL + "/"
    }

    deinit {
        downloadTask?.cancel()
        let s = session
        let m = models
        session = nil
        models = nil
        if let s { tinyasr_session_free(s) }
        if let m { tinyasr_free(m) }
    }

    func start(
        language: String,
        contextTitle: String,
        contextDescription: String,
        onReady: @escaping () -> Void,
        onPartial: @escaping (String) -> Void,
        onCommit: @escaping (String) -> Void,
        onEndOfUtterance: @escaping (Double) -> Void,
        onStatus: @escaping (String) -> Void,
        onError: @escaping (String) -> Void
    ) {
        worker.async { [weak self] in
            guard let self else { return }
            self.downloadTask?.cancel()
            self.downloadTask = nil
            self.freeSessionLocked()

            self.generation += 1
            let gen = self.generation
            self.active = true
            self.onReady = onReady
            self.onPartial = onPartial
            self.onCommit = onCommit
            self.onEndOfUtterance = onEndOfUtterance
            self.onStatus = onStatus
            self.onError = onError

            let pack = TinyAsrModels.pack(for: language)
            let vadURL = self.cacheDir.appendingPathComponent(TinyAsrModels.vadFileName)
            let asrURL = self.cacheDir.appendingPathComponent(TinyAsrModels.unpackedFileName(for: pack.fileName))

            do {
                try FileManager.default.createDirectory(at: self.cacheDir, withIntermediateDirectories: true)
            } catch {
                self.failLocked(gen: gen, message: "Couldn't create speech model cache: \(error.localizedDescription)")
                return
            }

            let needsVad = !Self.nonEmptyFile(at: vadURL)
            let needsAsr = !Self.nonEmptyFile(at: asrURL)
            if !needsVad && !needsAsr {
                self.openSessionLocked(
                    gen: gen,
                    asrURL: asrURL,
                    vadURL: vadURL,
                    langCode: pack.langCode,
                    title: contextTitle,
                    description: contextDescription
                )
                return
            }

            self.emitStatusLocked(gen: gen, "Downloading on-device speech model (one-time, ~34 MB)…")
            self.downloadTask = Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                do {
                    if needsVad {
                        try await self.downloadAndUnpack(gzName: TinyAsrModels.vadGzFileName, destination: vadURL)
                    }
                    try Task.checkCancellation()
                    if needsAsr {
                        try await self.downloadAndUnpack(gzName: pack.fileName, destination: asrURL)
                    }
                    try Task.checkCancellation()
                    self.worker.async { [weak self] in
                        self?.openSessionLocked(
                            gen: gen,
                            asrURL: asrURL,
                            vadURL: vadURL,
                            langCode: pack.langCode,
                            title: contextTitle,
                            description: contextDescription
                        )
                    }
                } catch is CancellationError {
                    return
                } catch {
                    self.worker.async { [weak self] in
                        self?.failLocked(gen: gen, message: "Couldn't download speech model: \(error.localizedDescription)")
                    }
                }
            }
        }
    }

    func updateContext(title: String, description: String) {
        worker.async { [weak self] in
            guard let self, self.active, let session = self.session else { return }
            self.applyContext(session: session, title: title, description: description)
        }
    }

    func pushAudio(_ pcm16: Data) {
        guard pcm16.count >= 2 else { return }
        worker.async { [weak self] in
            guard let self, self.active, let session = self.session else { return }
            let sampleCount = pcm16.count / 2
            var floats = [Float](repeating: 0, count: sampleCount)
            pcm16.withUnsafeBytes { raw in
                for i in 0..<sampleCount {
                    let sample = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
                    floats[i] = Float(sample) / 32768.0
                }
            }
            let gen = self.generation
            let rawPtr = floats.withUnsafeBufferPointer { buf in
                tinyasr_session_push(session, buf.baseAddress, buf.count)
            }
            self.dispatchEventsLocked(gen: gen, rawPtr: rawPtr)
        }
    }

    func flush() {
        worker.async { [weak self] in
            guard let self, self.active, let session = self.session else { return }
            let gen = self.generation
            let rawPtr = tinyasr_session_finish(session)
            self.dispatchEventsLocked(gen: gen, rawPtr: rawPtr)
        }
    }

    func stop() {
        worker.async { [weak self] in
            guard let self else { return }
            self.downloadTask?.cancel()
            self.downloadTask = nil
            self.active = false
            self.generation += 1
            self.freeSessionLocked()
            self.onReady = nil
            self.onPartial = nil
            self.onCommit = nil
            self.onEndOfUtterance = nil
            self.onStatus = nil
            self.onError = nil
        }
    }

    // MARK: - Internals (called on `worker` queue unless marked)

    private func openSessionLocked(
        gen: Int,
        asrURL: URL,
        vadURL: URL,
        langCode: String,
        title: String,
        description: String
    ) {
        guard gen == generation, active else { return }
        freeSessionLocked()

        if models == nil || loadedAsrPath != asrURL.path || loadedVadPath != vadURL.path {
            freeModelsLocked()
            var errBuf = [CChar](repeating: 0, count: 512)
            let loaded = asrURL.path.withCString { asrC in
                vadURL.path.withCString { vadC in
                    tinyasr_load_file(asrC, vadC, &errBuf, errBuf.count)
                }
            }
            guard let loaded else {
                // Remove corrupt/outdated cache files so next start re-downloads cleanly.
                try? FileManager.default.removeItem(at: asrURL)
                try? FileManager.default.removeItem(at: vadURL)
                let reason = String(cString: errBuf)
                failLocked(gen: gen, message: reason.isEmpty ? "Failed to load TinyASR model." : reason)
                return
            }
            models = loaded
            loadedAsrPath = asrURL.path
            loadedVadPath = vadURL.path
            tinyasr_set_parallel_for(loaded, tinyAsrGcdParallelFor, nil, applePerfCoreCount())
        }

        guard let models else { return }
        var errBuf = [CChar](repeating: 0, count: 512)
        let created = langCode.withCString { langC in
            tinyasr_session_new(models, langC, nil, 0, 0, &errBuf, errBuf.count)
        }
        guard let created else {
            let reason = String(cString: errBuf)
            failLocked(gen: gen, message: reason.isEmpty ? "Failed to start TinyASR session." : reason)
            return
        }
        session = created
        applyContext(session: created, title: title, description: description)
        let readyCb = onReady
        DispatchQueue.main.async {
            readyCb?()
        }
    }

    private func applyContext(session: OpaquePointer, title: String, description: String) {
        if title.isEmpty && description.isEmpty {
            tinyasr_session_set_context(session, nil, nil, nil, 0)
            return
        }
        title.withCString { tPtr in
            description.withCString { dPtr in
                tinyasr_session_set_context(
                    session,
                    title.isEmpty ? nil : tPtr,
                    description.isEmpty ? nil : dPtr,
                    nil,
                    0
                )
            }
        }
    }

    private func dispatchEventsLocked(gen: Int, rawPtr: UnsafePointer<CChar>?) {
        guard gen == generation, active, let rawPtr else { return }
        let jsonString = String(cString: rawPtr)
        guard !jsonString.isEmpty,
              let data = jsonString.data(using: .utf8),
              let parsed = try? JSON.parse(data) else { return }
        let events = parsed.array
        guard !events.isEmpty else { return }

        let partialCb = onPartial
        let commitCb = onCommit
        let eouCb = onEndOfUtterance

        for ev in events {
            guard let type = ev["type"].string else { continue }
            switch type {
            case "commit":
                let text = TinyAsrModels.joinWords(ev["words"].array)
                if !text.isEmpty {
                    DispatchQueue.main.async {
                        commitCb?(text)
                    }
                }
            case "partial":
                var combined = ev["open"].array
                combined.append(contentsOf: ev["tail"].array)
                let text = TinyAsrModels.joinWords(combined)
                DispatchQueue.main.async {
                    partialCb?(text)
                }
            case "eou":
                if let p = ev["p"].number {
                    DispatchQueue.main.async {
                        eouCb?(p)
                    }
                }
            default:
                break
            }
        }
    }

    private func emitStatusLocked(gen: Int, _ text: String) {
        guard gen == generation, active else { return }
        let cb = onStatus
        DispatchQueue.main.async {
            cb?(text)
        }
    }

    private func failLocked(gen: Int, message: String) {
        guard gen == generation else { return }
        active = false
        freeSessionLocked()
        let cb = onError
        DispatchQueue.main.async {
            cb?(message)
        }
    }

    private func freeSessionLocked() {
        if let s = session {
            tinyasr_session_free(s)
            session = nil
        }
    }

    private func freeModelsLocked() {
        if let m = models {
            tinyasr_free(m)
            models = nil
        }
        loadedAsrPath = nil
        loadedVadPath = nil
    }

    private static func nonEmptyFile(at url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else { return false }
        return size.int64Value > 0
    }

    private func downloadAndUnpack(gzName: String, destination: URL) async throws {
        guard let url = URL(string: baseURL + gzName) else {
            throw NSError(domain: "TinyAsrRecognizer", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid model URL."])
        }
        let (tempGz, response) = try await URLSession.shared.download(from: url)
        defer { try? FileManager.default.removeItem(at: tempGz) }
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "TinyAsrRecognizer", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode) downloading \(gzName)"])
        }
        try Self.gunzip(source: tempGz, destination: destination)
    }

    private static func gunzip(source: URL, destination: URL) throws {
        guard let gz = gzopen(source.path, "rb") else {
            throw NSError(domain: "TinyAsrRecognizer", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Couldn't open compressed model file."])
        }
        let tmpDst = destination.appendingPathExtension("tmp")
        FileManager.default.createFile(atPath: tmpDst.path, contents: nil)
        guard let out = FileHandle(forWritingAtPath: tmpDst.path) else {
            gzclose(gz)
            throw NSError(domain: "TinyAsrRecognizer", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "Couldn't create model cache file."])
        }
        var buf = [UInt8](repeating: 0, count: 65_536)
        do {
            while true {
                let readCount = buf.withUnsafeMutableBytes { ptr in
                    Int(gzread(gz, ptr.baseAddress, UInt32(ptr.count)))
                }
                if readCount < 0 {
                    throw NSError(domain: "TinyAsrRecognizer", code: 4,
                                  userInfo: [NSLocalizedDescriptionKey: "Failed decompressing speech model."])
                }
                if readCount == 0 { break }
                try out.write(contentsOf: buf[0..<readCount])
            }
            try out.close()
        } catch {
            try? out.close()
            gzclose(gz)
            try? FileManager.default.removeItem(at: tmpDst)
            throw error
        }
        let closeCode = gzclose(gz)
        guard closeCode == Z_OK else {
            try? FileManager.default.removeItem(at: tmpDst)
            throw NSError(domain: "TinyAsrRecognizer", code: Int(closeCode),
                          userInfo: [NSLocalizedDescriptionKey: "Speech model archive was truncated or corrupt."])
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: tmpDst, to: destination)
    }
}
