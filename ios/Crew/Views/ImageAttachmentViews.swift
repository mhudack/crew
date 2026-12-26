import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// An image picked from Photos, Camera, or the clipboard, already resized and
/// compressed for fast upload over SSH to `crewd`.
struct PendingImageAttachment: Identifiable, Equatable, @unchecked Sendable {
    /// Matches `crewd/stream.cpp`'s 8-image cap per turn.
    static let maxPerMessage = 8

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

    /// Reads all images currently on the general pasteboard, falling back to
    /// image item providers for formats like WebP/HEIC that `.images` may skip.
    @MainActor
    static func clipboardImagesAndProviders() -> (images: [UIImage], providers: [NSItemProvider]) {
        if let images = UIPasteboard.general.images, !images.isEmpty {
            return (images, [])
        }
        let providers = UIPasteboard.general.itemProviders.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) ||
            $0.canLoadObject(ofClass: UIImage.self)
        }
        return ([], providers)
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

/// Compact composer button that opens a menu for Photo Library, Camera, or
/// Clipboard image paste.
struct ImageAttachButton: View {
    @Binding var attachments: [PendingImageAttachment]
    @Binding var loadingCount: Int
    var maxCount: Int = PendingImageAttachment.maxPerMessage
    var disabled: Bool = false

    @State private var showingPhotos = false
    @State private var showingCamera = false
    @State private var pickerItems: [PhotosPickerItem] = []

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
                    Label(
                        UIPasteboard.general.numberOfItems > 1 ? "Paste Images" : "Paste Image",
                        systemImage: "doc.on.clipboard"
                    )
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
                PendingImageAttachment.appendImages(
                    [image],
                    to: $attachments,
                    loadingCount: $loadingCount,
                    maxCount: maxCount
                )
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
                if let raw = try? await item.loadTransferable(type: Data.self) {
                    let ready = await Task.detached(priority: .userInitiated) {
                        PendingImageAttachment.prepare(from: raw)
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
            if canAcceptImages && UIPasteboard.general.hasImages {
                return true
            }
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        if canAcceptImages && UIPasteboard.general.hasImages {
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
            $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) ||
            $0.canLoadObject(ofClass: UIImage.self)
        }) {
            return true
        }
        return super.canPaste(itemProviders)
    }

    override func paste(itemProviders: [NSItemProvider]) {
        if canAcceptImages {
            let imageProviders = itemProviders.filter {
                $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) ||
                $0.canLoadObject(ofClass: UIImage.self)
            }
            if !imageProviders.isEmpty {
                onPasteImageProviders?(imageProviders)
                return
            }
        }
        super.paste(itemProviders: itemProviders)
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

/// Renders images attached to a sent chat message (Agent Chat or Supervisor),
/// showing cached/direct thumbnails when sent from this iPhone or a compact
/// photo badge when sent from another device.
struct SentImageStrip: View {
    let paths: [String]
    var directImages: [UIImage] = []
    var alignment: HorizontalAlignment = .leading
    var isUploading: Bool = false

    @State private var previewImage: UIImage?

    private enum DisplayItem {
        case thumbnail(UIImage)
        case badge
    }

    private var items: [DisplayItem] {
        if !directImages.isEmpty {
            return directImages.map { .thumbnail($0) }
        }
        return paths.map { path in
            if let cached = UploadedImageCache.shared.image(forRemotePath: path) {
                return .thumbnail(cached)
            }
            return .badge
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
        }
    }

    private func stripRow(_ resolved: [DisplayItem]) -> some View {
        HStack(spacing: 8) {
            ForEach(Array(resolved.enumerated()), id: \.offset) { _, item in
                switch item {
                case .thumbnail(let image):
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
                            .opacity(isUploading ? 0.7 : 1)
                            .overlay {
                                if isUploading {
                                    ProgressView()
                                        .tint(.white)
                                        .padding(6)
                                        .background(Color.black.opacity(0.45), in: Circle())
                                }
                            }
                    }
                    .buttonStyle(.plain)
                case .badge:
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
