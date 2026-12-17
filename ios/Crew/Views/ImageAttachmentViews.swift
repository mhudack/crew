import PhotosUI
import SwiftUI
import UIKit

/// An image picked from Photos, Camera, or the clipboard, already resized and
/// compressed for fast upload over SSH to `crewd`.
struct PendingImageAttachment: Identifiable, Equatable, @unchecked Sendable {
    let id = UUID()
    let data: Data
    let ext: String
    let mime: String
    let thumbnail: UIImage

    static func == (lhs: PendingImageAttachment, rhs: PendingImageAttachment) -> Bool {
        lhs.id == rhs.id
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
/// the Supervisor stream without bloating `supervisor-stream.json`.
@MainActor
final class UploadedImageCache {
    static let shared = UploadedImageCache()

    private var memory: [String: UIImage] = [:]
    private var order: [String] = []
    private let maxMemoryCount = 80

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
        guard !key.isEmpty else { return nil }
        if let hit = memory[key] { return hit }
        if let url = fileURL(forKey: key), let data = try? Data(contentsOf: url), let img = UIImage(data: data) {
            memory[key] = img
            order.append(key)
            return img
        }
        return nil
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

/// Compact composer button that opens a menu for Photo Library, Camera, or
/// Clipboard image paste.
struct ImageAttachButton: View {
    @Binding var attachments: [PendingImageAttachment]
    var maxCount: Int = 4
    var disabled: Bool = false

    @State private var showingPhotos = false
    @State private var showingCamera = false
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var loadingCount = 0

    private var remainingSlots: Int { max(0, maxCount - attachments.count) }

    var body: some View {
        Menu {
            Button {
                showingPhotos = true
            } label: {
                Label("Photo Library", systemImage: "photo.on.rectangle")
            }
            .disabled(remainingSlots == 0)

            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button {
                    showingCamera = true
                } label: {
                    Label("Take Photo", systemImage: "camera")
                }
                .disabled(remainingSlots == 0)
            }

            if UIPasteboard.general.hasImages {
                Button {
                    pasteFromClipboard()
                } label: {
                    Label("Paste Image", systemImage: "doc.on.clipboard")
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
        .accessibilityLabel("Attach image")
        .photosPicker(
            isPresented: $showingPhotos,
            selection: $pickerItems,
            maxSelectionCount: max(1, remainingSlots),
            matching: .images
        )
        .onChange(of: pickerItems) { _, items in
            guard !items.isEmpty else { return }
            let picked = items
            pickerItems = []
            loadPickedItems(picked)
        }
        .fullScreenCover(isPresented: $showingCamera) {
            CameraImagePicker { image in
                guard remainingSlots > 0 else { return }
                loadingCount += 1
                Task.detached(priority: .userInitiated) {
                    let prepared = PendingImageAttachment.prepare(from: image)
                    await MainActor.run {
                        loadingCount = max(0, loadingCount - 1)
                        if let prepared, attachments.count < maxCount {
                            attachments.append(prepared)
                        }
                    }
                }
            }
            .ignoresSafeArea()
        }
    }

    private func loadPickedItems(_ items: [PhotosPickerItem]) {
        loadingCount += items.count
        for item in items {
            Task {
                let raw = try? await item.loadTransferable(type: Data.self)
                var prepared: PendingImageAttachment? = nil
                if let raw {
                    prepared = await Task.detached(priority: .userInitiated) {
                        PendingImageAttachment.prepare(from: raw)
                    }.value
                }
                await MainActor.run {
                    loadingCount = max(0, loadingCount - 1)
                    if let prepared, attachments.count < maxCount {
                        attachments.append(prepared)
                    }
                }
            }
        }
    }

    private func pasteFromClipboard() {
        guard remainingSlots > 0, let image = UIPasteboard.general.image else { return }
        loadingCount += 1
        Task.detached(priority: .userInitiated) {
            let prepared = PendingImageAttachment.prepare(from: image)
            await MainActor.run {
                loadingCount = max(0, loadingCount - 1)
                if let prepared, attachments.count < maxCount {
                    attachments.append(prepared)
                }
            }
        }
    }
}

/// Horizontal preview strip of pending images above a chat composer.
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
                                .accessibilityLabel("Remove attached image")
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

/// Renders images attached to a sent Supervisor stream message (cached thumbnail
/// when sent from this iPhone, or a compact photo badge on other devices).
struct SentImageStrip: View {
    let paths: [String]
    @State private var previewImage: UIImage?

    var body: some View {
        if !paths.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(paths, id: \.self) { path in
                        if let image = UploadedImageCache.shared.image(forRemotePath: path) {
                            Button {
                                previewImage = image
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
                            }
                            .buttonStyle(.plain)
                        } else {
                            HStack(spacing: 5) {
                                Image(systemName: "photo")
                                    .font(.caption)
                                Text("Image")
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
        }
    }
}

private struct CameraImagePicker: UIViewControllerRepresentable {
    let onPick: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let parent: CameraImagePicker
        init(_ parent: CameraImagePicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage {
                parent.onPick(image)
            }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.dismiss()
        }
    }
}
