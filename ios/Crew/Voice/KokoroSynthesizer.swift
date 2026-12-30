import CrewKit
import Foundation
import SherpaOnnxC

/// Thread-safe generation counter shared between main thread `cancel()` and
/// the C progress callback running on the synthesis worker queue.
private final class KokoroCancelState: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: Int = 0

    func nextGeneration() -> Int {
        lock.lock()
        defer { lock.unlock() }
        generation += 1
        return generation
    }

    func currentGeneration() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }
}

private final class KokoroCallbackBox {
    let cancelState: KokoroCancelState
    let generation: Int
    let onChunk: (Data) -> Void
    var emittedAny = false

    init(cancelState: KokoroCancelState, generation: Int, onChunk: @escaping (Data) -> Void) {
        self.cancelState = cancelState
        self.generation = generation
        self.onChunk = onChunk
    }
}

private func kokoroProgressCallback(
    _ samples: UnsafePointer<Float>?,
    _ n: Int32,
    _ progress: Float,
    _ arg: UnsafeMutableRawPointer?
) -> Int32 {
    guard let arg else { return 0 }
    let box = Unmanaged<KokoroCallbackBox>.fromOpaque(arg).takeUnretainedValue()
    guard box.cancelState.currentGeneration() == box.generation else { return 0 }
    if let samples, n > 0 {
        let buf = UnsafeBufferPointer(start: samples, count: Int(n))
        let pcm = KokoroModels.floatToPcm16(buf)
        if !pcm.isEmpty {
            box.emittedAny = true
            let cb = box.onChunk
            DispatchQueue.main.async {
                cb(pcm)
            }
        }
    }
    return 1
}

/// On-device Kokoro-82M INT8 TTS engine for Crew iOS via sherpa-onnx v2.0.4 (Apache-2.0).
/// Lazily downloads `tokens.txt`, `lexicon-us-en.txt`, `voices.bin`, and `model.int8.onnx`
/// (~148 MB total) on first use into `Caches/kokoro-v1_0/`, then streams 24 kHz mono
/// Int16 PCM directly to `VoiceAudio` with instant barge-in cancellation.
final class KokoroSynthesizer: SpeechSynthesizer, @unchecked Sendable {
    private let worker = DispatchQueue(label: "com.hudack.crew.kokoro", qos: .userInitiated)
    private let cancelState = KokoroCancelState()
    private let cacheDir: URL
    private let baseURL: String

    private var tts: OpaquePointer?
    private var loadedModelPath: String?
    private var downloadTask: Task<Void, Never>?

    init(cacheDir: URL? = nil, baseURL: String = KokoroModels.defaultBaseURL) {
        if let cacheDir {
            self.cacheDir = cacheDir
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            self.cacheDir = caches.appendingPathComponent("kokoro-v1_0", isDirectory: true)
        }
        self.baseURL = baseURL.hasSuffix("/") ? baseURL : baseURL + "/"
    }

    deinit {
        downloadTask?.cancel()
        let engine = tts
        tts = nil
        if let engine {
            SherpaOnnxDestroyOfflineTts(engine)
        }
    }

    func synthesize(
        text: String,
        voice: String,
        speed: Float,
        onChunk: @escaping (Data) -> Void,
        onStatus: @escaping (String) -> Void,
        onComplete: @escaping (Result<Void, Error>) -> Void
    ) {
        let gen = cancelState.nextGeneration()
        let clean = KokoroModels.normalizeText(text)
        if clean.isEmpty {
            DispatchQueue.main.async {
                onComplete(.success(()))
            }
            return
        }
        let sid = KokoroModels.speakerId(for: voice)
        let effectiveSpeed = speed > 0 ? speed : 1.0

        worker.async { [weak self] in
            guard let self else { return }
            self.downloadTask?.cancel()
            self.downloadTask = nil
            guard self.cancelState.currentGeneration() == gen else { return }

            do {
                try FileManager.default.createDirectory(at: self.cacheDir, withIntermediateDirectories: true)
            } catch {
                self.finishLocked(gen: gen, result: .failure(error), onComplete: onComplete)
                return
            }

            let missing = KokoroModels.requiredFiles.filter {
                !Self.nonEmptyFile(at: self.cacheDir.appendingPathComponent($0))
            }
            if missing.isEmpty {
                self.runSynthesisLocked(
                    gen: gen,
                    text: clean,
                    sid: sid,
                    speed: effectiveSpeed,
                    onChunk: onChunk,
                    onComplete: onComplete
                )
                return
            }

            DispatchQueue.main.async {
                onStatus("Downloading on-device Kokoro voice model (one-time, ~148 MB)…")
            }
            self.downloadTask = Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                do {
                    for file in missing {
                        try Task.checkCancellation()
                        guard self.cancelState.currentGeneration() == gen else { return }
                        let dst = self.cacheDir.appendingPathComponent(file)
                        try await self.downloadFile(name: file, destination: dst)
                    }
                    try Task.checkCancellation()
                    self.worker.async { [weak self] in
                        self?.runSynthesisLocked(
                            gen: gen,
                            text: clean,
                            sid: sid,
                            speed: effectiveSpeed,
                            onChunk: onChunk,
                            onComplete: onComplete
                        )
                    }
                } catch is CancellationError {
                    return
                } catch {
                    self.worker.async { [weak self] in
                        self?.finishLocked(gen: gen, result: .failure(error), onComplete: onComplete)
                    }
                }
            }
        }
    }

    func cancel() {
        _ = cancelState.nextGeneration()
        worker.async { [weak self] in
            self?.downloadTask?.cancel()
            self?.downloadTask = nil
        }
    }

    // MARK: - Internals (worker queue)

    private func runSynthesisLocked(
        gen: Int,
        text: String,
        sid: Int32,
        speed: Float,
        onChunk: @escaping (Data) -> Void,
        onComplete: @escaping (Result<Void, Error>) -> Void
    ) {
        guard cancelState.currentGeneration() == gen else { return }

        let modelURL = cacheDir.appendingPathComponent(KokoroModels.modelFileName)
        let voicesURL = cacheDir.appendingPathComponent(KokoroModels.voicesFileName)
        let tokensURL = cacheDir.appendingPathComponent(KokoroModels.tokensFileName)
        let lexiconURL = cacheDir.appendingPathComponent(KokoroModels.lexiconFileName)

        if tts == nil || loadedModelPath != modelURL.path {
            freeTtsLocked()
            let created: OpaquePointer? = modelURL.path.withCString { modelC in
                voicesURL.path.withCString { voicesC in
                    tokensURL.path.withCString { tokensC in
                        lexiconURL.path.withCString { lexiconC in
                            "cpu".withCString { providerC in
                                var cfg = SherpaOnnxOfflineTtsConfig()
                                cfg.model.kokoro.model = modelC
                                cfg.model.kokoro.voices = voicesC
                                cfg.model.kokoro.tokens = tokensC
                                cfg.model.kokoro.lexicon = lexiconC
                                cfg.model.kokoro.length_scale = 1.0
                                cfg.model.num_threads = 2
                                cfg.model.debug = 0
                                cfg.model.provider = providerC
                                cfg.max_num_sentences = 1
                                cfg.silence_scale = 0.2
                                return SherpaOnnxCreateOfflineTts(&cfg)
                            }
                        }
                    }
                }
            }
            guard let created else {
                // Clear corrupt model files so the next turn re-downloads cleanly.
                try? FileManager.default.removeItem(at: modelURL)
                try? FileManager.default.removeItem(at: voicesURL)
                let err = NSError(domain: "KokoroSynthesizer", code: 10,
                                  userInfo: [NSLocalizedDescriptionKey: "Failed to load Kokoro TTS model."])
                finishLocked(gen: gen, result: .failure(err), onComplete: onComplete)
                return
            }
            tts = created
            loadedModelPath = modelURL.path
        }

        guard let tts, cancelState.currentGeneration() == gen else { return }

        let box = KokoroCallbackBox(cancelState: cancelState, generation: gen, onChunk: onChunk)
        let unmanaged = Unmanaged.passRetained(box)
        defer { unmanaged.release() }

        var genCfg = SherpaOnnxGenerationConfig()
        genCfg.sid = sid
        genCfg.speed = speed
        genCfg.silence_scale = 0.2

        let audio = text.withCString { textC in
            SherpaOnnxOfflineTtsGenerateWithConfig(
                tts,
                textC,
                &genCfg,
                kokoroProgressCallback,
                unmanaged.toOpaque()
            )
        }
        if let audio {
            if !box.emittedAny,
               cancelState.currentGeneration() == gen,
               let samples = audio.pointee.samples,
               audio.pointee.n > 0 {
                let pcm = KokoroModels.floatToPcm16(UnsafeBufferPointer(start: samples, count: Int(audio.pointee.n)))
                if !pcm.isEmpty {
                    DispatchQueue.main.async {
                        onChunk(pcm)
                    }
                }
            }
            SherpaOnnxDestroyOfflineTtsGeneratedAudio(audio)
        }

        finishLocked(gen: gen, result: .success(()), onComplete: onComplete)
    }

    private func finishLocked(gen: Int, result: Result<Void, Error>, onComplete: @escaping (Result<Void, Error>) -> Void) {
        guard cancelState.currentGeneration() == gen else { return }
        DispatchQueue.main.async {
            onComplete(result)
        }
    }

    private func freeTtsLocked() {
        if let engine = tts {
            SherpaOnnxDestroyOfflineTts(engine)
            tts = nil
        }
        loadedModelPath = nil
    }

    private static func nonEmptyFile(at url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else { return false }
        return size.int64Value > 0
    }

    private func downloadFile(name: String, destination: URL) async throws {
        guard let url = URL(string: baseURL + name) else {
            throw NSError(domain: "KokoroSynthesizer", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid Kokoro model URL."])
        }
        let (tempURL, response) = try await URLSession.shared.download(from: url)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "KokoroSynthesizer", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode) downloading \(name)"])
        }
        let tmpDst = destination.appendingPathExtension("tmp")
        try? FileManager.default.removeItem(at: tmpDst)
        try FileManager.default.moveItem(at: tempURL, to: tmpDst)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: tmpDst, to: destination)
    }
}
