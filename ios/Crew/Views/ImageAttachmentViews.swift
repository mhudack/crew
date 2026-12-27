import AVFoundation
import AVKit
import CrewKit
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Disk-backed video transferable for `PhotosPickerItem` so large iPhone videos
/// are copied directly to a temp file without loading the entire file into RAM.
struct PickedVideoTransferable: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let dir = PendingImageAttachment.pendingMediaDirectory
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension.lowercased()
            let dest = dir.appending(path: "picked-\(UUID().uuidString.lowercased()).\(ext)")
            try FileManager.default.copyItem(at: received.file, to: dest)
            return PickedVideoTransferable(url: dest)
        }
    }
}

/// An image or video picked from Photos, Camera, Files, or the clipboard,
/// prepared for upload over SSH to `crewd`.
struct PendingImageAttachment: Identifiable, Equatable, @unchecked Sendable {
    enum MediaKind: Sendable, Equatable {
        case image
        case video
    }

    /// Matches `crewd/stream.cpp`'s 8-attachment cap per turn.
    static let maxPerMessage = 8
    /// Matches `crewd/daemon.cpp`'s 256 MiB chunked media upload cap.
    static let maxVideoBytes: Int64 = 256 * 1024 * 1024

    let id = UUID()
    let kind: MediaKind
    let data: Data
    let fileURL: URL?
    let ext: String
    let mime: String
    let thumbnail: UIImage
    let duration: TimeInterval?

    var isVideo: Bool { kind == .video }

    var formattedDuration: String? {
        guard isVideo, let duration, duration.isFinite, duration >= 0 else { return nil }
        let total = Int(duration.rounded())
        let hours = total / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, mins, secs)
        }
        return String(format: "%d:%02d", mins, secs)
    }

    init(
        data: Data,
        ext: String,
        mime: String,
        thumbnail: UIImage,
        kind: MediaKind = .image,
        fileURL: URL? = nil,
        duration: TimeInterval? = nil
    ) {
        self.kind = kind
        self.data = data
        self.fileURL = fileURL
        self.ext = ext
        self.mime = mime
        self.thumbnail = thumbnail
        self.duration = duration
    }

    init(
        videoURL: URL,
        ext: String,
        mime: String,
        thumbnail: UIImage,
        duration: TimeInterval?
    ) {
        self.kind = .video
        self.data = Data()
        self.fileURL = videoURL
        self.ext = ext
        self.mime = mime
        self.thumbnail = thumbnail
        self.duration = duration
    }

    static func == (lhs: PendingImageAttachment, rhs: PendingImageAttachment) -> Bool {
        lhs.id == rhs.id
    }

    nonisolated static var pendingMediaDirectory: URL {
        URL.cachesDirectory.appending(path: "crew-pending-media")
    }

    nonisolated static func pruneStalePendingMedia() {
        let dir = pendingMediaDirectory
        let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for url in entries {
            if let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
               let mtime = values.contentModificationDate,
               mtime < cutoff {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// Downscales large photos (max 2048px longest edge) and encodes as JPEG
    /// so iPhone camera shots stay fast over cellular and under API size limits.
    nonisolated static func prepare(from rawData: Data) -> PendingImageAttachment? {
        guard let image = UIImage(data: rawData) else { return nil }
        return prepare(from: image)
    }

    nonisolated static func prepare(from image: UIImage) -> PendingImageAttachment? {
        let maxDimension: CGFloat = 2048
        let normalized = resized(image, maxDimension: maxDimension)
        guard let jpeg = normalized.jpegData(compressionQuality: 0.85), !jpeg.isEmpty else {
            return nil
        }
        let thumb = resized(normalized, maxDimension: 320)
        return PendingImageAttachment(data: jpeg, ext: "jpg", mime: "image/jpeg", thumbnail: thumb)
    }

    /// Prepares a video from a local file URL: extracts poster thumbnail and
    /// duration, and normalizes `.mov`/large videos into H.264 `.mp4` on disk
    /// so agents and tools across macOS/Linux handle them cleanly.
    nonisolated static func prepareVideo(from sourceURL: URL, deleteSourceWhenDone: Bool = false) async -> PendingImageAttachment? {
        defer {
            if deleteSourceWhenDone {
                try? FileManager.default.removeItem(at: sourceURL)
            }
        }
        pruneStalePendingMedia()
        let dir = pendingMediaDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let asset = AVURLAsset(url: sourceURL)
        var durationSeconds: TimeInterval?
        if let cm = try? await asset.load(.duration) {
            let sec = CMTimeGetSeconds(cm)
            if sec.isFinite && sec >= 0 {
                durationSeconds = sec
            }
        }

        let thumb = await generateVideoThumbnail(for: asset) ?? fallbackVideoThumbnail()

        let rawExt = sourceURL.pathExtension.lowercased()
        let sourceSize = fileSize(of: sourceURL) ?? 0
        let fastPathLimit: Int64 = 24 * 1024 * 1024

        // Fast path: already a compact .mp4 under 24 MiB -> copy without re-encoding.
        if rawExt == "mp4", sourceSize > 0, sourceSize <= fastPathLimit {
            let dest = dir.appending(path: "ready-\(UUID().uuidString.lowercased()).mp4")
            if (try? FileManager.default.copyItem(at: sourceURL, to: dest)) != nil {
                return PendingImageAttachment(
                    videoURL: dest,
                    ext: "mp4",
                    mime: "video/mp4",
                    thumbnail: thumb,
                    duration: durationSeconds
                )
            }
        }

        // Export/transcode to H.264 .mp4 for broad compatibility and smaller uploads.
        let presets = [
            AVAssetExportPreset1920x1080,
            AVAssetExportPreset1280x720,
            AVAssetExportPresetMediumQuality,
            AVAssetExportPresetPassthrough,
        ]
        var exportedURL: URL?
        for preset in presets {
            let candidate = dir.appending(path: "ready-\(UUID().uuidString.lowercased()).mp4")
            if await exportToMP4(asset: asset, preset: preset, outputURL: candidate) {
                let outSize = fileSize(of: candidate) ?? 0
                if outSize > 0 && outSize <= maxVideoBytes {
                    // If a 1080p export is still huge (> 180 MiB), try medium quality.
                    if outSize > 180 * 1024 * 1024 && preset != AVAssetExportPresetMediumQuality {
                        let smaller = dir.appending(path: "ready-\(UUID().uuidString.lowercased()).mp4")
                        if await exportToMP4(asset: asset, preset: AVAssetExportPresetMediumQuality, outputURL: smaller),
                           let smallSize = fileSize(of: smaller), smallSize > 0, smallSize <= maxVideoBytes {
                            try? FileManager.default.removeItem(at: candidate)
                            exportedURL = smaller
                            break
                        }
                        try? FileManager.default.removeItem(at: smaller)
                    }
                    exportedURL = candidate
                    break
                }
                try? FileManager.default.removeItem(at: candidate)
            }
        }

        if let exportedURL {
            return PendingImageAttachment(
                videoURL: exportedURL,
                ext: "mp4",
                mime: "video/mp4",
                thumbnail: thumb,
                duration: durationSeconds
            )
        }

        // Fallback for container formats AVFoundation can't transcode (e.g. .webm/.mkv):
        // upload the original file if supported by crewd and under the size limit.
        let supportedRawExts: Set<String> = ["mp4", "mov", "webm", "m4v", "mkv"]
        if supportedRawExts.contains(rawExt), sourceSize > 0, sourceSize <= maxVideoBytes {
            let dest = dir.appending(path: "ready-\(UUID().uuidString.lowercased()).\(rawExt)")
            if (try? FileManager.default.copyItem(at: sourceURL, to: dest)) != nil {
                return PendingImageAttachment(
                    videoURL: dest,
                    ext: rawExt,
                    mime: videoMime(forExtension: rawExt),
                    thumbnail: thumb,
                    duration: durationSeconds
                )
            }
        }
        return nil
    }

    nonisolated static func videoMime(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "mov": return "video/quicktime"
        case "webm": return "video/webm"
        case "m4v": return "video/x-m4v"
        case "mkv": return "video/x-matroska"
        default: return "video/mp4"
        }
    }

    nonisolated private static func fileSize(of url: URL) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let num = attrs[.size] as? NSNumber else { return nil }
        return num.int64Value
    }

    nonisolated private static func exportToMP4(asset: AVURLAsset, preset: String, outputURL: URL) async -> Bool {
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else { return false }
        guard session.supportedFileTypes.contains(.mp4) else { return false }
        session.outputURL = outputURL
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        await withCheckedContinuation { continuation in
            session.exportAsynchronously {
                continuation.resume()
            }
        }
        if session.status == .completed {
            return true
        }
        try? FileManager.default.removeItem(at: outputURL)
        return false
    }

    nonisolated static func generateVideoThumbnail(for asset: AVURLAsset) async -> UIImage? {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        for time in [CMTime(seconds: 0.1, preferredTimescale: 600), .zero] {
            if let result = try? await generator.image(at: time) {
                return UIImage(cgImage: result.image)
            }
        }
        return nil
    }

    nonisolated static func fallbackVideoThumbnail() -> UIImage {
        let size = CGSize(width: 320, height: 240)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIColor.secondarySystemFill.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }

    /// Loads either a photo or a video from a `PhotosPickerItem`.
    static func loadPickedItem(_ item: PhotosPickerItem) async -> PendingImageAttachment? {
        let isVideo = item.supportedContentTypes.contains {
            $0.conforms(to: .movie) || $0.conforms(to: .video)
        }
        if isVideo {
            if let movie = try? await item.loadTransferable(type: PickedVideoTransferable.self) {
                return await prepareVideo(from: movie.url, deleteSourceWhenDone: true)
            }
        }
        if let raw = try? await item.loadTransferable(type: Data.self) {
            return await Task.detached(priority: .userInitiated) {
                PendingImageAttachment.prepare(from: raw)
            }.value
        }
        return nil
    }

    static func providerHasSupportedMedia(_ provider: NSItemProvider) -> Bool {
        provider.hasItemConformingToTypeIdentifier(UTType.image.identifier)
            || provider.canLoadObject(ofClass: UIImage.self)
            || provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
            || provider.hasItemConformingToTypeIdentifier(UTType.video.identifier)
    }

    /// Reads all images or videos currently on the general pasteboard, falling
    /// back to item providers for videos and formats like WebP/HEIC.
    @MainActor
    static func clipboardImagesAndProviders() -> (images: [UIImage], providers: [NSItemProvider]) {
        let videoProviders = UIPasteboard.general.itemProviders.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
                || $0.hasItemConformingToTypeIdentifier(UTType.video.identifier)
        }
        if !videoProviders.isEmpty {
            return ([], videoProviders)
        }
        if let images = UIPasteboard.general.images, !images.isEmpty {
            return (images, [])
        }
        let providers = UIPasteboard.general.itemProviders.filter {
            providerHasSupportedMedia($0)
        }
        return ([], providers)
    }

    @MainActor
    static var clipboardHasSupportedMedia: Bool {
        if UIPasteboard.general.hasImages { return true }
        return UIPasteboard.general.itemProviders.contains { providerHasSupportedMedia($0) }
    }

    /// Compresses one or more pasted `UIImage`s off the main thread in order and
    /// appends them up to `maxCount`.
    @MainActor
    static func appendImages(
        _ images: [UIImage],
        to attachments: Binding<[PendingImageAttachment]>,
        loadingCount: Binding<Int>,
        maxCount: Int = PendingImageAttachment.maxPerMessage
    ) {
        let remaining = max(0, maxCount - attachments.wrappedValue.count)
        let batch = Array(images.prefix(remaining))
        guard !batch.isEmpty else { return }
        loadingCount.wrappedValue += batch.count
        Task { @MainActor in
            let prepared = await Task.detached(priority: .userInitiated) {
                batch.compactMap { PendingImageAttachment.prepare(from: $0) }
            }.value
            loadingCount.wrappedValue = max(0, loadingCount.wrappedValue - batch.count)
            let slots = max(0, maxCount - attachments.wrappedValue.count)
            guard slots > 0, !prepared.isEmpty else { return }
            attachments.wrappedValue.append(contentsOf: prepared.prefix(slots))
        }
    }

    /// Loads one or more pasted `NSItemProvider` images in order, compresses
    /// them off the main thread, and appends them up to `maxCount`.
    @MainActor
    static func appendImageProviders(
        _ providers: [NSItemProvider],
        to attachments: Binding<[PendingImageAttachment]>,
        loadingCount: Binding<Int>,
        maxCount: Int = PendingImageAttachment.maxPerMessage
    ) {
        let remaining = max(0, maxCount - attachments.wrappedValue.count)
        let batch = Array(providers.prefix(remaining))
        guard !batch.isEmpty else { return }
        loadingCount.wrappedValue += batch.count
        Task { @MainActor in
            var prepared: [PendingImageAttachment] = []
            for provider in batch {
                if let item = await loadPrepared(from: provider) {
                    prepared.append(item)
                }
            }
            loadingCount.wrappedValue = max(0, loadingCount.wrappedValue - batch.count)
            let slots = max(0, maxCount - attachments.wrappedValue.count)
            guard slots > 0, !prepared.isEmpty else { return }
            attachments.wrappedValue.append(contentsOf: prepared.prefix(slots))
        }
    }

    static func loadPrepared(from provider: NSItemProvider) async -> PendingImageAttachment? {
        if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
            || provider.hasItemConformingToTypeIdentifier(UTType.video.identifier) {
            let typeId = provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
                ? UTType.movie.identifier
                : UTType.video.identifier
            let copiedURL: URL? = await withCheckedContinuation { continuation in
                _ = provider.loadFileRepresentation(forTypeIdentifier: typeId) { url, _ in
                    guard let url else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let dir = pendingMediaDirectory
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let ext = url.pathExtension.isEmpty ? "mov" : url.pathExtension.lowercased()
                    let dest = dir.appending(path: "pasted-\(UUID().uuidString.lowercased()).\(ext)")
                    if (try? FileManager.default.copyItem(at: url, to: dest)) != nil {
                        continuation.resume(returning: dest)
                    } else {
                        continuation.resume(returning: nil)
                    }
                }
            }
            if let copiedURL {
                return await prepareVideo(from: copiedURL, deleteSourceWhenDone: true)
            }
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            let data: Data? = await withCheckedContinuation { continuation in
                _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    continuation.resume(returning: data)
                }
            }
            if let data {
                return await Task.detached(priority: .userInitiated) {
                    PendingImageAttachment.prepare(from: data)
                }.value
            }
        }
        if provider.canLoadObject(ofClass: UIImage.self) {
            let image: UIImage? = await withCheckedContinuation { continuation in
                _ = provider.loadObject(ofClass: UIImage.self) { object, _ in
                    continuation.resume(returning: object as? UIImage)
                }
            }
            if let image {
                return await Task.detached(priority: .userInitiated) {
                    PendingImageAttachment.prepare(from: image)
                }.value
            }
        }
        return nil
    }

    nonisolated private static func resized(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return image }
        let longest = max(size.width, size.height)
        let scale = longest > maxDimension ? maxDimension / longest : 1.0
        let target = CGSize(width: max(1, (size.width * scale).rounded()),
                            height: max(1, (size.height * scale).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}

/// Lightweight local thumbnail cache keyed by the remote path returned by
/// `crewd` (`/tmp/crew-paste-<uuid>.jpg`), so sent images render immediately in
/// both Agent Chat and Supervisor Chat without bloating JSON streams.
@MainActor
final class UploadedImageCache {
    static let shared = UploadedImageCache()

    private var memory: [String: UIImage] = [:]
    private var order: [String] = []
    private let maxMemoryCount = 80

    private var turnPaths: [String: [String]] = [:]
    private var turnOrder: [String] = []
    private var turnMapLoaded = false
    private let maxTurnMapCount = 200

    private init() {}

    func store(_ image: UIImage, forRemotePath path: String) {
        let key = cacheKey(for: path)
        guard !key.isEmpty else { return }
        memory[key] = image
        order.removeAll { $0 == key }
        order.append(key)
        if order.count > maxMemoryCount, let oldest = order.first {
            order.removeFirst()
            memory.removeValue(forKey: oldest)
        }
        if let data = image.jpegData(compressionQuality: 0.82), let url = fileURL(forKey: key) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    func image(forRemotePath path: String) -> UIImage? {
        let key = cacheKey(for: path)
        guard !key.isEmpty, key != "image" else { return nil }
        if let hit = memory[key] { return hit }
        if let url = fileURL(forKey: key), let data = try? Data(contentsOf: url), let img = UIImage(data: data) {
            memory[key] = img
            order.append(key)
            return img
        }
        return nil
    }

    /// Best-effort local copy of recently uploaded videos so tapping a sent
    /// video in Chat plays it back immediately on this iPhone.
    func storeVideo(from localURL: URL, forRemotePath path: String) {
        let key = cacheKey(for: path)
        guard !key.isEmpty, let dest = videoFileURL(forKey: key) else { return }
        let dir = dest.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: dest)
        try? FileManager.default.copyItem(at: localURL, to: dest)
        pruneVideoCache(in: dir, keepMax: 10)
    }

    func videoURL(forRemotePath path: String) -> URL? {
        let key = cacheKey(for: path)
        guard !key.isEmpty, let url = videoFileURL(forKey: key) else { return nil }
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func videoFileURL(forKey key: String) -> URL? {
        guard !key.isEmpty, !key.contains("/") else { return nil }
        return URL.cachesDirectory.appending(path: "crew-uploaded-videos/\(key)")
    }

    private func pruneVideoCache(in dir: URL, keepMax: Int) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ), files.count > keepMax else { return }
        let sorted = files.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lDate > rDate
        }
        for stale in sorted.dropFirst(keepMax) {
            try? FileManager.default.removeItem(at: stale)
        }
    }

    /// Persists the mapping from an agent transcript turn key to the remote image
    /// paths uploaded from this phone so thumbnails survive app restarts even
    /// when the agent's JSONL transcript replaces paths with inline image blocks.
    func bindPaths(_ paths: [String], toTurnKey key: String) {
        let cleaned = paths.filter { !$0.isEmpty }
        guard !key.isEmpty, !cleaned.isEmpty else { return }
        loadTurnMapIfNeeded()
        turnPaths[key] = cleaned
        turnOrder.removeAll { $0 == key }
        turnOrder.append(key)
        while turnOrder.count > maxTurnMapCount, let oldest = turnOrder.first {
            turnOrder.removeFirst()
            turnPaths.removeValue(forKey: oldest)
        }
        saveTurnMap()
    }

    func paths(forTurnKey key: String) -> [String] {
        guard !key.isEmpty else { return [] }
        loadTurnMapIfNeeded()
        return turnPaths[key] ?? []
    }

    private func loadTurnMapIfNeeded() {
        guard !turnMapLoaded else { return }
        turnMapLoaded = true
        guard let data = try? Data(contentsOf: turnMapURL),
              let decoded = try? JSONDecoder().decode(PersistedTurnMap.self, from: data) else {
            return
        }
        turnPaths = decoded.paths
        turnOrder = decoded.order
    }

    private func saveTurnMap() {
        let payload = PersistedTurnMap(paths: turnPaths, order: turnOrder)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? FileManager.default.createDirectory(at: turnMapURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: turnMapURL, options: .atomic)
    }

    private struct PersistedTurnMap: Codable {
        let paths: [String: [String]]
        let order: [String]
    }

    private var turnMapURL: URL {
        URL.cachesDirectory.appending(path: "crew-uploaded-images/turn-map.json")
    }

    private func cacheKey(for path: String) -> String {
        let name = URL(fileURLWithPath: path).lastPathComponent
        return name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func fileURL(forKey key: String) -> URL? {
        guard !key.isEmpty, !key.contains("/") else { return nil }
        return URL.cachesDirectory.appending(path: "crew-uploaded-images/\(key)")
    }
}

/// Compact composer button that opens a menu for Photo/Video Library, Camera,
/// Files, or Clipboard paste.
struct ImageAttachButton: View {
    @Binding var attachments: [PendingImageAttachment]
    @Binding var loadingCount: Int
    var maxCount: Int = PendingImageAttachment.maxPerMessage
    var disabled: Bool = false

    @State private var showingPhotos = false
    @State private var showingCamera = false
    @State private var cameraMode: UIImagePickerController.CameraCaptureMode = .photo
    @State private var showingFiles = false
    @State private var pickerItems: [PhotosPickerItem] = []

    private var remainingSlots: Int { max(0, maxCount - attachments.count) }

    var body: some View {
        Menu {
            Button {
                showingPhotos = true
            } label: {
                Label("Photos & Videos", systemImage: "photo.on.rectangle")
            }
            .disabled(remainingSlots == 0)

            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button {
                    cameraMode = .photo
                    showingCamera = true
                } label: {
                    Label("Take Photo", systemImage: "camera")
                }
                .disabled(remainingSlots == 0)

                Button {
                    cameraMode = .video
                    showingCamera = true
                } label: {
                    Label("Record Video", systemImage: "video")
                }
                .disabled(remainingSlots == 0)
            }

            Button {
                showingFiles = true
            } label: {
                Label("Files", systemImage: "folder")
            }
            .disabled(remainingSlots == 0)

            if PendingImageAttachment.clipboardHasSupportedMedia {
                Button {
                    pasteFromClipboard()
                } label: {
                    Label("Paste", systemImage: "doc.on.clipboard")
                }
                .disabled(remainingSlots == 0)
            }
        } label: {
            Group {
                if loadingCount > 0 {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 26))
                        .foregroundStyle((disabled || remainingSlots == 0) ? Color(.tertiaryLabel) : Color.secondary)
                }
            }
            .frame(width: 28, height: 28)
        }
        .disabled(disabled || remainingSlots == 0)
        .accessibilityLabel("Attach photo or video")
        .photosPicker(
            isPresented: $showingPhotos,
            selection: $pickerItems,
            maxSelectionCount: max(1, remainingSlots),
            matching: .any(of: [.images, .videos])
        )
        .onChange(of: pickerItems) { _, items in
            guard !items.isEmpty else { return }
            let picked = items
            pickerItems = []
            loadPickedItems(picked)
        }
        .fileImporter(
            isPresented: $showingFiles,
            allowedContentTypes: [.image, .movie, .video],
            allowsMultipleSelection: true
        ) { result in
            guard case .success(let urls) = result, !urls.isEmpty else { return }
            loadPickedFiles(urls)
        }
        .fullScreenCover(isPresented: $showingCamera) {
            CameraImagePicker(initialMode: cameraMode) { image in
                PendingImageAttachment.appendImages(
                    [image],
                    to: $attachments,
                    loadingCount: $loadingCount,
                    maxCount: maxCount
                )
            } onPickVideo: { videoURL in
                loadCameraVideo(videoURL)
            }
            .ignoresSafeArea()
        }
    }

    private func loadPickedItems(_ items: [PhotosPickerItem]) {
        let batch = Array(items.prefix(remainingSlots))
        guard !batch.isEmpty else { return }
        loadingCount += batch.count
        Task { @MainActor in
            var prepared: [PendingImageAttachment] = []
            for item in batch {
                if let ready = await PendingImageAttachment.loadPickedItem(item) {
                    prepared.append(ready)
                }
            }
            loadingCount = max(0, loadingCount - batch.count)
            let slots = max(0, maxCount - attachments.count)
            guard slots > 0, !prepared.isEmpty else { return }
            attachments.append(contentsOf: prepared.prefix(slots))
        }
    }

    private func loadPickedFiles(_ urls: [URL]) {
        let batch = Array(urls.prefix(remainingSlots))
        guard !batch.isEmpty else { return }
        loadingCount += batch.count
        Task { @MainActor in
            var prepared: [PendingImageAttachment] = []
            for url in batch {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let type = UTType(filenameExtension: url.pathExtension)
                if type?.conforms(to: .movie) == true || type?.conforms(to: .video) == true
                    || TranscriptTurn.isVideoPath(url.path) {
                    if let ready = await PendingImageAttachment.prepareVideo(from: url) {
                        prepared.append(ready)
                    }
                } else if let data = try? Data(contentsOf: url) {
                    let ready = await Task.detached(priority: .userInitiated) {
                        PendingImageAttachment.prepare(from: data)
                    }.value
                    if let ready {
                        prepared.append(ready)
                    }
                }
            }
            loadingCount = max(0, loadingCount - batch.count)
            let slots = max(0, maxCount - attachments.count)
            guard slots > 0, !prepared.isEmpty else { return }
            attachments.append(contentsOf: prepared.prefix(slots))
        }
    }

    private func loadCameraVideo(_ url: URL) {
        guard remainingSlots > 0 else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        loadingCount += 1
        Task { @MainActor in
            let ready = await PendingImageAttachment.prepareVideo(from: url, deleteSourceWhenDone: true)
            loadingCount = max(0, loadingCount - 1)
            guard let ready, remainingSlots > 0 else { return }
            attachments.append(ready)
        }
    }

    private func pasteFromClipboard() {
        guard remainingSlots > 0 else { return }
        let payload = PendingImageAttachment.clipboardImagesAndProviders()
        if !payload.images.isEmpty {
            PendingImageAttachment.appendImages(
                payload.images,
                to: $attachments,
                loadingCount: $loadingCount,
                maxCount: maxCount
            )
        } else if !payload.providers.isEmpty {
            PendingImageAttachment.appendImageProviders(
                payload.providers,
                to: $attachments,
                loadingCount: $loadingCount,
                maxCount: maxCount
            )
        }
    }
}

/// Multi-line composer text input backed by `UITextView` that natively accepts
/// pasting single or multiple images directly from the iOS edit menu, `⌘V`,
/// three-finger paste, or Universal Clipboard — alongside normal text paste.
struct ComposerTextInput: View {
    let placeholder: String
    @Binding var text: String
    @Binding var isFocused: Bool
    @Binding var attachments: [PendingImageAttachment]
    @Binding var loadingCount: Int
    var maxImages: Int = PendingImageAttachment.maxPerMessage
    var imagesDisabled: Bool = false
    var minLines: Int = 1
    var maxLines: Int? = 5
    var contentInsets: UIEdgeInsets = UIEdgeInsets(top: 7, left: 12, bottom: 7, right: 12)
    var returnKeyType: UIReturnKeyType = .default
    var onSubmit: (() -> Void)? = nil

    var body: some View {
        ComposerTextViewRepresentable(
            placeholder: placeholder,
            text: $text,
            isFocused: $isFocused,
            attachments: $attachments,
            loadingCount: $loadingCount,
            maxImages: maxImages,
            imagesDisabled: imagesDisabled,
            minLines: minLines,
            maxLines: maxLines,
            contentInsets: contentInsets,
            returnKeyType: returnKeyType,
            onSubmit: onSubmit
        )
        .frame(maxWidth: .infinity, maxHeight: maxLines == nil ? CGFloat.infinity : nil)
    }
}

private struct ComposerTextViewRepresentable: UIViewRepresentable {
    let placeholder: String
    @Binding var text: String
    @Binding var isFocused: Bool
    @Binding var attachments: [PendingImageAttachment]
    @Binding var loadingCount: Int
    var maxImages: Int
    var imagesDisabled: Bool
    var minLines: Int
    var maxLines: Int?
    var contentInsets: UIEdgeInsets
    var returnKeyType: UIReturnKeyType
    var onSubmit: (() -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> PasteableTextView {
        let view = PasteableTextView(frame: .zero, textContainer: nil)
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.font = UIFont.preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textColor = .label
        view.autocapitalizationType = .sentences
        view.autocorrectionType = .default
        view.isScrollEnabled = true
        view.alwaysBounceVertical = false
        view.textContainer.lineFragmentPadding = 0
        view.textContainerInset = contentInsets
        view.returnKeyType = returnKeyType
        view.enablesReturnKeyAutomatically = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.placeholder = placeholder
        view.clampsScrollOffsetWhenFitting = maxLines != nil
        view.text = text
        configureCallbacks(view, coordinator: context.coordinator)
        return view
    }

    func updateUIView(_ uiView: PasteableTextView, context: Context) {
        context.coordinator.parent = self
        configureCallbacks(uiView, coordinator: context.coordinator)

        if uiView.placeholder != placeholder {
            uiView.placeholder = placeholder
        }
        if uiView.textContainerInset != contentInsets {
            uiView.textContainerInset = contentInsets
            uiView.setNeedsLayout()
        }
        if uiView.returnKeyType != returnKeyType {
            uiView.returnKeyType = returnKeyType
            if uiView.isFirstResponder {
                uiView.reloadInputViews()
            }
        }
        uiView.clampsScrollOffsetWhenFitting = maxLines != nil

        let canAccept = !imagesDisabled && attachments.count < maxImages
        uiView.canAcceptImages = canAccept

        // Never overwrite active IME/dictation composition.
        if uiView.markedTextRange == nil && uiView.text != text {
            uiView.text = text
            uiView.invalidateIntrinsicContentSize()
        }
        uiView.accessibilityLabel = text.isEmpty ? placeholder : nil

        if let pending = context.coordinator.pendingFocusFromUIKit {
            if isFocused == pending {
                context.coordinator.pendingFocusFromUIKit = nil
            }
        } else {
            uiView.wantsFocus = isFocused
            if isFocused && !uiView.isFirstResponder && uiView.window != nil {
                DispatchQueue.main.async {
                    guard uiView.wantsFocus, uiView.window != nil, !uiView.isFirstResponder else { return }
                    uiView.becomeFirstResponder()
                }
            } else if !isFocused && uiView.isFirstResponder {
                DispatchQueue.main.async {
                    guard !uiView.wantsFocus, uiView.isFirstResponder else { return }
                    uiView.resignFirstResponder()
                }
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PasteableTextView, context: Context) -> CGSize? {
        let font = uiView.font ?? UIFont.preferredFont(forTextStyle: .body)
        let insets = uiView.textContainerInset
        let verticalPadding = insets.top + insets.bottom
        let minHeight = ceil(font.lineHeight * CGFloat(max(1, minLines)) + verticalPadding)

        func measuredHeight(for width: CGFloat) -> CGFloat {
            let fitting = ceil(uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
            if let maxLines {
                let maxHeight = ceil(font.lineHeight * CGFloat(max(minLines, maxLines)) + verticalPadding)
                return min(max(fitting, minHeight), maxHeight)
            }
            if let proposedHeight = proposal.height, proposedHeight.isFinite, proposedHeight > 0 {
                return max(minHeight, proposedHeight)
            }
            return max(fitting, minHeight)
        }

        if let proposedWidth = proposal.width {
            if proposedWidth <= 0 {
                return CGSize(width: 0, height: minHeight)
            }
            if proposedWidth.isFinite {
                return CGSize(width: proposedWidth, height: measuredHeight(for: proposedWidth))
            }
            // SwiftUI's outer `.frame(maxWidth: .infinity)` handles infinite
            // width flexibility; keep the UIView measurement finite.
            let fallbackWidth = uiView.bounds.width > 0 ? uiView.bounds.width : 200
            return CGSize(width: fallbackWidth, height: measuredHeight(for: fallbackWidth))
        }

        let idealWidth = uiView.bounds.width > 0 ? uiView.bounds.width : 200
        return CGSize(width: idealWidth, height: measuredHeight(for: idealWidth))
    }

    private func configureCallbacks(_ uiView: PasteableTextView, coordinator: Coordinator) {
        uiView.onPasteImages = { [weak coordinator] images in
            guard let coordinator else { return }
            let parent = coordinator.parent
            PendingImageAttachment.appendImages(
                images,
                to: parent.$attachments,
                loadingCount: parent.$loadingCount,
                maxCount: parent.maxImages
            )
        }
        uiView.onPasteImageProviders = { [weak coordinator] providers in
            guard let coordinator else { return }
            let parent = coordinator.parent
            PendingImageAttachment.appendImageProviders(
                providers,
                to: parent.$attachments,
                loadingCount: parent.$loadingCount,
                maxCount: parent.maxImages
            )
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ComposerTextViewRepresentable
        var pendingFocusFromUIKit: Bool?

        init(_ parent: ComposerTextViewRepresentable) {
            self.parent = parent
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if !parent.isFocused {
                pendingFocusFromUIKit = true
                DispatchQueue.main.async {
                    self.parent.isFocused = true
                }
            }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            if parent.isFocused {
                pendingFocusFromUIKit = false
                DispatchQueue.main.async {
                    self.parent.isFocused = false
                }
            }
        }

        func textViewDidChange(_ textView: UITextView) {
            let updated = textView.text ?? ""
            if let pasteable = textView as? PasteableTextView {
                pasteable.updatePlaceholderVisibility()
            }
            if parent.text != updated {
                parent.text = updated
            }
            textView.invalidateIntrinsicContentSize()
        }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            if let onSubmit = parent.onSubmit, text == "\n", textView.markedTextRange == nil {
                onSubmit()
                return false
            }
            return true
        }
    }
}

final class PasteableTextView: UITextView {
    private let placeholderLabel = UILabel()

    var wantsFocus = false
    var clampsScrollOffsetWhenFitting = true
    var onPasteImages: (([UIImage]) -> Void)?
    var onPasteImageProviders: (([NSItemProvider]) -> Void)?

    var canAcceptImages = true {
        didSet {
            if oldValue != canAcceptImages {
                updatePasteConfiguration()
            }
        }
    }

    var placeholder: String = "" {
        didSet {
            placeholderLabel.text = placeholder
            updatePlaceholderVisibility()
        }
    }

    override var text: String! {
        didSet {
            updatePlaceholderVisibility()
        }
    }

    override var font: UIFont? {
        didSet {
            placeholderLabel.font = font
        }
    }

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        placeholderLabel.font = font ?? UIFont.preferredFont(forTextStyle: .body)
        placeholderLabel.adjustsFontForContentSizeCategory = true
        placeholderLabel.textColor = .placeholderText
        placeholderLabel.numberOfLines = 1
        placeholderLabel.lineBreakMode = .byTruncatingTail
        placeholderLabel.isUserInteractionEnabled = false
        placeholderLabel.isAccessibilityElement = false
        addSubview(placeholderLabel)
        updatePasteConfiguration()
        updatePlaceholderVisibility()
    }

    private func updatePasteConfiguration() {
        var types = [UTType.plainText.identifier]
        if canAcceptImages {
            types.insert(UTType.movie.identifier, at: 0)
            types.insert(UTType.image.identifier, at: 0)
        }
        pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: types)
    }

    func updatePlaceholderVisibility() {
        placeholderLabel.isHidden = !(text ?? "").isEmpty
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if wantsFocus, window != nil, !isFirstResponder {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.wantsFocus, self.window != nil, !self.isFirstResponder else { return }
                self.becomeFirstResponder()
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let inset = textContainerInset
        let padding = textContainer.lineFragmentPadding
        let x = inset.left + padding
        let width = max(0, bounds.width - inset.left - inset.right - padding * 2)
        let lineHeight = (placeholderLabel.font ?? UIFont.preferredFont(forTextStyle: .body)).lineHeight
        placeholderLabel.frame = CGRect(x: x, y: inset.top, width: width, height: ceil(lineHeight))
        if clampsScrollOffsetWhenFitting, contentSize.height <= bounds.height + 1, contentOffset.y != 0 {
            contentOffset = .zero
        }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(UIResponderStandardEditActions.paste(_:)) {
            if canAcceptImages && PendingImageAttachment.clipboardHasSupportedMedia {
                return true
            }
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        if canAcceptImages && PendingImageAttachment.clipboardHasSupportedMedia {
            let payload = PendingImageAttachment.clipboardImagesAndProviders()
            if !payload.images.isEmpty {
                onPasteImages?(payload.images)
                return
            }
            if !payload.providers.isEmpty {
                onPasteImageProviders?(payload.providers)
                return
            }
        }
        super.paste(sender)
    }

    override func canPaste(_ itemProviders: [NSItemProvider]) -> Bool {
        if canAcceptImages && itemProviders.contains(where: {
            PendingImageAttachment.providerHasSupportedMedia($0)
        }) {
            return true
        }
        return super.canPaste(itemProviders)
    }

    override func paste(itemProviders: [NSItemProvider]) {
        if canAcceptImages {
            let mediaProviders = itemProviders.filter {
                PendingImageAttachment.providerHasSupportedMedia($0)
            }
            if !mediaProviders.isEmpty {
                onPasteImageProviders?(mediaProviders)
                return
            }
        }
        super.paste(itemProviders: itemProviders)
    }
}

/// Horizontal preview strip of pending images/videos above a chat composer.
struct AttachmentPreviewStrip: View {
    @Binding var attachments: [PendingImageAttachment]
    var isUploading: Bool = false

    var body: some View {
        if !attachments.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(attachments) { item in
                        ZStack(alignment: .topTrailing) {
                            Image(uiImage: item.thumbnail)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 58, height: 58)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay {
                                    if item.isVideo {
                                        ZStack {
                                            Image(systemName: "play.fill")
                                                .font(.system(size: 15, weight: .semibold))
                                                .foregroundStyle(.white)
                                                .padding(7)
                                                .background(Color.black.opacity(0.55), in: Circle())
                                            if let dur = item.formattedDuration {
                                                VStack {
                                                    Spacer()
                                                    HStack {
                                                        Spacer()
                                                        Text(dur)
                                                            .font(.system(size: 9, weight: .semibold).monospacedDigit())
                                                            .foregroundStyle(.white)
                                                            .padding(.horizontal, 4)
                                                            .padding(.vertical, 1)
                                                            .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                                    }
                                                }
                                                .padding(3)
                                            }
                                        }
                                    }
                                }
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(Color.secondary.opacity(0.25), lineWidth: 0.75)
                                )
                                .opacity(isUploading ? 0.6 : 1)

                            if !isUploading {
                                Button {
                                    attachments.removeAll { $0.id == item.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 18))
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, Color.black.opacity(0.72))
                                }
                                .offset(x: 5, y: -5)
                                .accessibilityLabel(item.isVideo ? "Remove attached video" : "Remove attached image")
                            }
                        }
                        .padding(.top, 6)
                        .padding(.trailing, 4)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            }
        }
    }
}

/// Renders images and videos attached to a sent chat message (Agent Chat or
/// Supervisor), showing cached/direct thumbnails when sent from this iPhone
/// (with tap-to-play for cached videos) or compact media badges when sent from
/// another device.
struct SentImageStrip: View {
    let paths: [String]
    var directImages: [UIImage] = []
    var directVideoFlags: [Bool] = []
    var directVideoURLs: [URL?] = []
    var alignment: HorizontalAlignment = .leading
    var isUploading: Bool = false

    @State private var previewImage: UIImage?
    @State private var previewVideoURL: URL?

    private enum DisplayItem {
        case thumbnail(image: UIImage, isVideo: Bool, videoURL: URL?)
        case badge(isVideo: Bool)
    }

    private var items: [DisplayItem] {
        if !directImages.isEmpty {
            return directImages.enumerated().map { idx, img in
                let path = idx < paths.count ? paths[idx] : nil
                let isVideo = (idx < directVideoFlags.count && directVideoFlags[idx])
                    || (path.map { TranscriptTurn.isVideoPath($0) } ?? false)
                let directURL = idx < directVideoURLs.count ? directVideoURLs[idx] : nil
                let cachedURL = path.flatMap { UploadedImageCache.shared.videoURL(forRemotePath: $0) }
                return .thumbnail(image: img, isVideo: isVideo, videoURL: directURL ?? cachedURL)
            }
        }
        return paths.map { path in
            let isVideo = TranscriptTurn.isVideoPath(path)
            if let cached = UploadedImageCache.shared.image(forRemotePath: path) {
                let videoURL = isVideo ? UploadedImageCache.shared.videoURL(forRemotePath: path) : nil
                return .thumbnail(image: cached, isVideo: isVideo, videoURL: videoURL)
            }
            return .badge(isVideo: isVideo)
        }
    }

    var body: some View {
        let resolved = items
        if !resolved.isEmpty {
            Group {
                if resolved.count <= 2 {
                    stripRow(resolved)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        stripRow(resolved)
                    }
                    .defaultScrollAnchor(alignment == .trailing ? UnitPoint.trailing : UnitPoint.leading)
                }
            }
            .sheet(isPresented: Binding(
                get: { previewImage != nil },
                set: { if !$0 { previewImage = nil } }
            )) {
                if let previewImage {
                    NavigationStack {
                        ZStack {
                            Color.black.ignoresSafeArea()
                            Image(uiImage: previewImage)
                                .resizable()
                                .scaledToFit()
                        }
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { self.previewImage = nil }
                            }
                        }
                    }
                }
            }
            .sheet(isPresented: Binding(
                get: { previewVideoURL != nil },
                set: { if !$0 { previewVideoURL = nil } }
            )) {
                if let previewVideoURL {
                    NavigationStack {
                        VideoPlayerSheet(url: previewVideoURL)
                            .ignoresSafeArea()
                            .toolbar {
                                ToolbarItem(placement: .confirmationAction) {
                                    Button("Done") { self.previewVideoURL = nil }
                                }
                            }
                    }
                }
            }
        }
    }

    private func stripRow(_ resolved: [DisplayItem]) -> some View {
        HStack(spacing: 8) {
            ForEach(Array(resolved.enumerated()), id: \.offset) { _, item in
                switch item {
                case .thumbnail(let image, let isVideo, let videoURL):
                    Button {
                        if isVideo, let videoURL {
                            previewVideoURL = videoURL
                        } else {
                            previewImage = image
                        }
                    } label: {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 112, height: 84)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(Color.secondary.opacity(0.25), lineWidth: 0.75)
                            )
                            .opacity(isUploading ? 0.7 : 1)
                            .overlay {
                                if isUploading {
                                    ProgressView()
                                        .tint(.white)
                                        .padding(6)
                                        .background(Color.black.opacity(0.45), in: Circle())
                                } else if isVideo {
                                    Image(systemName: "play.fill")
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .padding(9)
                                        .background(Color.black.opacity(0.55), in: Circle())
                                }
                            }
                    }
                    .buttonStyle(.plain)
                case .badge(let isVideo):
                    HStack(spacing: 5) {
                        Image(systemName: isVideo ? "video.fill" : "photo")
                            .font(.caption)
                        Text(isVideo ? "Video" : "Image")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
                }
            }
        }
    }
}

private struct VideoPlayerSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        let player = AVPlayer(url: url)
        controller.player = player
        player.play()
        return controller
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {}

    static func dismantleUIViewController(_ uiViewController: AVPlayerViewController, coordinator: ()) {
        uiViewController.player?.pause()
        uiViewController.player = nil
    }
}

private struct CameraImagePicker: UIViewControllerRepresentable {
    var initialMode: UIImagePickerController.CameraCaptureMode = .photo
    let onPick: (UIImage) -> Void
    let onPickVideo: (URL) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        let available = UIImagePickerController.availableMediaTypes(for: .camera) ?? []
        var types: [String] = []
        if available.contains(UTType.image.identifier) {
            types.append(UTType.image.identifier)
        }
        if available.contains(UTType.movie.identifier) {
            types.append(UTType.movie.identifier)
        }
        if !types.isEmpty {
            picker.mediaTypes = types
        }
        if initialMode == .video, types.contains(UTType.movie.identifier) {
            picker.cameraCaptureMode = .video
            picker.videoQuality = .typeHigh
            picker.videoMaximumDuration = 180
        }
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let parent: CameraImagePicker
        init(_ parent: CameraImagePicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let mediaURL = info[.mediaURL] as? URL {
                let dir = PendingImageAttachment.pendingMediaDirectory
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let ext = mediaURL.pathExtension.isEmpty ? "mov" : mediaURL.pathExtension.lowercased()
                let copied = dir.appending(path: "camera-\(UUID().uuidString.lowercased()).\(ext)")
                if (try? FileManager.default.copyItem(at: mediaURL, to: copied)) != nil {
                    parent.onPickVideo(copied)
                }
            } else if let image = info[.originalImage] as? UIImage {
                parent.onPick(image)
            }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.dismiss()
        }
    }
}
