import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// A compressed image prepared for fast, low-memory upload over SSH from the
/// Share Extension.
struct SharedImageItem: Identifiable, Equatable, @unchecked Sendable {
    static let maxCount = 8

    let id = UUID()
    let data: Data
    let ext: String
    let mime: String
    let thumbnail: UIImage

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
                           let type = UTType(filenameExtension: fileURL.pathExtension),
                           type.conforms(to: .image) {
                            if images.count < SharedImageItem.maxCount,
                               let prepared = await downsampleOnBackground(url: fileURL) {
                                images.append(prepared)
                            }
                            continue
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
                           let type = UTType(filenameExtension: url.pathExtension),
                           type.conforms(to: .image) {
                            if images.count < SharedImageItem.maxCount,
                               let prepared = await downsampleOnBackground(url: url) {
                                images.append(prepared)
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
