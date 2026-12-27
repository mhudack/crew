import AVFoundation
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// A compressed image or disk-backed video prepared for low-memory upload over
/// SSH from the Share Extension.
struct SharedImageItem: Identifiable, Equatable, @unchecked Sendable {
    static let maxCount = 8
    static let maxVideoBytes: Int64 = 256 * 1024 * 1024

    let id = UUID()
    let isVideo: Bool
    let data: Data
    let fileURL: URL?
    let ext: String
    let mime: String
    let thumbnail: UIImage
    let duration: TimeInterval?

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
        isVideo: Bool = false,
        fileURL: URL? = nil,
        duration: TimeInterval? = nil
    ) {
        self.isVideo = isVideo
        self.data = data
        self.fileURL = fileURL
        self.ext = ext
        self.mime = mime
        self.thumbnail = thumbnail
        self.duration = duration
    }

    static func == (lhs: SharedImageItem, rhs: SharedImageItem) -> Bool {
        lhs.id == rhs.id
    }
}

struct SharedPayload: Sendable {
    var images: [SharedImageItem]
    var suggestedText: String
}

/// Extracts images, text, and URLs from `NSExtensionItem` attachments using
/// ImageIO downsampling so 12–48 MP iPhone screenshots and photos stay well
/// inside the iOS Share Extension memory ceiling (~120 MB).
enum ShareImageProcessor {
    static func extract(from extensionItems: [NSExtensionItem]) async -> SharedPayload {
        var images: [SharedImageItem] = []
        var textParts: [String] = []
        var seenText: Set<String> = []

        func appendText(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seenText.insert(trimmed).inserted else { return }
            textParts.append(trimmed)
        }

        for item in extensionItems {
            let providers = item.attachments ?? []
            var itemHadAttachmentText = false

            for provider in providers {
                if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
                    || provider.hasItemConformingToTypeIdentifier(UTType.video.identifier) {
                    if images.count < SharedImageItem.maxCount {
                        let typeId = provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
                            ? UTType.movie.identifier
                            : UTType.video.identifier
                        if let prepared = await loadVideo(from: provider, typeIdentifier: typeId) {
                            images.append(prepared)
                        }
                    }
                    continue
                }

                if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                    if images.count < SharedImageItem.maxCount,
                       let prepared = await loadImage(from: provider, typeIdentifier: UTType.image.identifier) {
                        images.append(prepared)
                    }
                    continue
                }

                if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                    if let fileURL = await loadURL(from: provider, typeIdentifier: UTType.fileURL.identifier) {
                        if fileURL.isFileURL,
                           let type = UTType(filenameExtension: fileURL.pathExtension) {
                            if type.conforms(to: .movie) || type.conforms(to: .video) {
                                if images.count < SharedImageItem.maxCount,
                                   let prepared = await prepareVideoOnBackground(url: fileURL) {
                                    images.append(prepared)
                                }
                                continue
                            }
                            if type.conforms(to: .image) {
                                if images.count < SharedImageItem.maxCount,
                                   let prepared = await downsampleOnBackground(url: fileURL) {
                                    images.append(prepared)
                                }
                                continue
                            }
                        }
                        if !fileURL.isFileURL {
                            appendText(fileURL.absoluteString)
                            itemHadAttachmentText = true
                            continue
                        }
                    }
                }

                if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                    if let url = await loadURL(from: provider, typeIdentifier: UTType.url.identifier) {
                        if url.isFileURL,
                           let type = UTType(filenameExtension: url.pathExtension) {
                            if type.conforms(to: .movie) || type.conforms(to: .video) {
                                if images.count < SharedImageItem.maxCount,
                                   let prepared = await prepareVideoOnBackground(url: url) {
                                    images.append(prepared)
                                }
                            } else if type.conforms(to: .image) {
                                if images.count < SharedImageItem.maxCount,
                                   let prepared = await downsampleOnBackground(url: url) {
                                    images.append(prepared)
                                }
                            }
                        } else if !url.isFileURL {
                            appendText(url.absoluteString)
                            itemHadAttachmentText = true
                        }
                    }
                    continue
                }

                if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                    if let text = await loadText(from: provider) {
                        appendText(text)
                        itemHadAttachmentText = true
                    }
                }
            }

            // Fallback to attributedContentText if no explicit text/URL attachment was included.
            if !itemHadAttachmentText,
               let content = item.attributedContentText?.string,
               !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                appendText(content)
            }
        }

        return SharedPayload(
            images: images,
            suggestedText: textParts.joined(separator: "\n")
        )
    }

    private static var shareMediaDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("crew-share-media", isDirectory: true)
    }

    private static func loadVideo(from provider: NSItemProvider, typeIdentifier: String) async -> SharedImageItem? {
        let copiedURL: URL? = await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, _ in
                guard let url else {
                    continuation.resume(returning: nil)
                    return
                }
                let dir = shareMediaDirectory
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let ext = url.pathExtension.isEmpty ? "mov" : url.pathExtension.lowercased()
                let dest = dir.appendingPathComponent("in-\(UUID().uuidString.lowercased()).\(ext)")
                if (try? FileManager.default.copyItem(at: url, to: dest)) != nil {
                    continuation.resume(returning: dest)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
        guard let copiedURL else { return nil }
        return await prepareVideo(from: copiedURL, deleteSourceWhenDone: true)
    }

    private static func prepareVideoOnBackground(url: URL) async -> SharedImageItem? {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        return await prepareVideo(from: url, deleteSourceWhenDone: false)
    }

    private static func prepareVideo(from sourceURL: URL, deleteSourceWhenDone: Bool) async -> SharedImageItem? {
        defer {
            if deleteSourceWhenDone {
                try? FileManager.default.removeItem(at: sourceURL)
            }
        }
        let dir = shareMediaDirectory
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

        if rawExt == "mp4", sourceSize > 0, sourceSize <= fastPathLimit {
            let dest = dir.appendingPathComponent("out-\(UUID().uuidString.lowercased()).mp4")
            if (try? FileManager.default.copyItem(at: sourceURL, to: dest)) != nil {
                return SharedImageItem(
                    data: Data(),
                    ext: "mp4",
                    mime: "video/mp4",
                    thumbnail: thumb,
                    isVideo: true,
                    fileURL: dest,
                    duration: durationSeconds
                )
            }
        }

        let presets = [
            AVAssetExportPreset1920x1080,
            AVAssetExportPreset1280x720,
            AVAssetExportPresetMediumQuality,
            AVAssetExportPresetPassthrough,
        ]
        for preset in presets {
            let candidate = dir.appendingPathComponent("out-\(UUID().uuidString.lowercased()).mp4")
            if await exportToMP4(asset: asset, preset: preset, outputURL: candidate),
               let outSize = fileSize(of: candidate), outSize > 0, outSize <= SharedImageItem.maxVideoBytes {
                return SharedImageItem(
                    data: Data(),
                    ext: "mp4",
                    mime: "video/mp4",
                    thumbnail: thumb,
                    isVideo: true,
                    fileURL: candidate,
                    duration: durationSeconds
                )
            }
            try? FileManager.default.removeItem(at: candidate)
        }

        let supportedRawExts: Set<String> = ["mp4", "mov", "webm", "m4v", "mkv"]
        if supportedRawExts.contains(rawExt), sourceSize > 0, sourceSize <= SharedImageItem.maxVideoBytes {
            let dest = dir.appendingPathComponent("out-\(UUID().uuidString.lowercased()).\(rawExt)")
            if (try? FileManager.default.copyItem(at: sourceURL, to: dest)) != nil {
                return SharedImageItem(
                    data: Data(),
                    ext: rawExt,
                    mime: videoMime(forExtension: rawExt),
                    thumbnail: thumb,
                    isVideo: true,
                    fileURL: dest,
                    duration: durationSeconds
                )
            }
        }
        return nil
    }

    private static func videoMime(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "mov": return "video/quicktime"
        case "webm": return "video/webm"
        case "m4v": return "video/x-m4v"
        case "mkv": return "video/x-matroska"
        default: return "video/mp4"
        }
    }

    private static func fileSize(of url: URL) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let num = attrs[.size] as? NSNumber else { return nil }
        return num.int64Value
    }

    private static func exportToMP4(asset: AVURLAsset, preset: String, outputURL: URL) async -> Bool {
        guard let session = AVAssetExportSession(asset: asset, presetName: preset),
              session.supportedFileTypes.contains(.mp4) else { return false }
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

    private static func generateVideoThumbnail(for asset: AVURLAsset) async -> UIImage? {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 240)
        for time in [CMTime(seconds: 0.1, preferredTimescale: 600), .zero] {
            if let result = try? await generator.image(at: time) {
                return UIImage(cgImage: result.image)
            }
        }
        return nil
    }

    private static func fallbackVideoThumbnail() -> UIImage {
        let size = CGSize(width: 240, height: 180)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIColor.secondarySystemFill.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }

    private static func loadImage(from provider: NSItemProvider, typeIdentifier: String) async -> SharedImageItem? {
        // Prefer file-backed streaming with CGImageSourceCreateWithURL to avoid
        // loading full uncompressed bitmaps into RAM inside the extension.
        let fromFile: SharedImageItem? = await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, _ in
                guard let url else {
                    continuation.resume(returning: nil)
                    return
                }
                // `url` is only valid during this callback, so downsample synchronously here.
                let prepared = downsample(url: url)
                continuation.resume(returning: prepared)
            }
        }
        if let fromFile { return fromFile }

        let data: Data? = await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, _ in
                continuation.resume(returning: data)
            }
        }
        if let data {
            return await Task.detached(priority: .userInitiated) {
                downsample(data: data)
            }.value
        }

        if provider.canLoadObject(ofClass: UIImage.self) {
            let image: UIImage? = await withCheckedContinuation { continuation in
                _ = provider.loadObject(ofClass: UIImage.self) { object, _ in
                    continuation.resume(returning: object as? UIImage)
                }
            }
            if let image {
                return await Task.detached(priority: .userInitiated) {
                    prepare(from: image)
                }.value
            }
        }
        return nil
    }

    private static func loadURL(from provider: NSItemProvider, typeIdentifier: String) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadItem(forTypeIdentifier: typeIdentifier, options: nil) { item, _ in
                if let url = item as? URL {
                    continuation.resume(returning: url)
                } else if let data = item as? Data, let str = String(data: data, encoding: .utf8), let url = URL(string: str) {
                    continuation.resume(returning: url)
                } else if let str = item as? String, let url = URL(string: str) {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private static func loadText(from provider: NSItemProvider) async -> String? {
        await withCheckedContinuation { continuation in
            _ = provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                if let str = item as? String {
                    continuation.resume(returning: str)
                } else if let data = item as? Data {
                    continuation.resume(returning: String(data: data, encoding: .utf8))
                } else if let attr = item as? NSAttributedString {
                    continuation.resume(returning: attr.string)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private static func downsampleOnBackground(url: URL) async -> SharedImageItem? {
        await Task.detached(priority: .userInitiated) {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            return downsample(url: url)
        }.value
    }

    nonisolated private static func downsample(url: URL) -> SharedImageItem? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return downsample(source: source)
    }

    nonisolated private static func downsample(data: Data) -> SharedImageItem? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return downsample(source: source)
    }

    nonisolated private static func downsample(source: CGImageSource) -> SharedImageItem? {
        let fullOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048,
        ]
        guard let cgFull = CGImageSourceCreateThumbnailAtIndex(source, 0, fullOptions as CFDictionary) else {
            return nil
        }
        let fullImage = UIImage(cgImage: cgFull)
        guard let jpeg = fullImage.jpegData(compressionQuality: 0.85), !jpeg.isEmpty else {
            return nil
        }

        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 240,
        ]
        let thumbImage: UIImage
        if let cgThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
            thumbImage = UIImage(cgImage: cgThumb)
        } else {
            thumbImage = fullImage
        }
        return SharedImageItem(data: jpeg, ext: "jpg", mime: "image/jpeg", thumbnail: thumbImage)
    }

    nonisolated private static func prepare(from image: UIImage) -> SharedImageItem? {
        let resizedFull = resize(image, maxDimension: 2048)
        guard let jpeg = resizedFull.jpegData(compressionQuality: 0.85), !jpeg.isEmpty else {
            return nil
        }
        let thumb = resize(resizedFull, maxDimension: 240)
        return SharedImageItem(data: jpeg, ext: "jpg", mime: "image/jpeg", thumbnail: thumb)
    }

    nonisolated private static func resize(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return image }
        let longest = max(size.width, size.height)
        let scale = longest > maxDimension ? maxDimension / longest : 1.0
        let target = CGSize(
            width: max(1, (size.width * scale).rounded()),
            height: max(1, (size.height * scale).rounded())
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}
