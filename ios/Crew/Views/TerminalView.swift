import CoreText
import CrewKit
import PhotosUI
import SwiftUI
import UIKit

/// Font metrics for the terminal: pixel-snapped cell width, line height, and
/// the four faces it draws with. Defaults to bundled JetBrains Mono.
final class TerminalFont: Equatable {
    let size: CGFloat
    let choice: TerminalFontChoice
    let scale: CGFloat
    let regular: CTFont
    let bold: CTFont
    let italic: CTFont
    let boldItalic: CTFont
    let cellWidth: CGFloat
    let lineHeight: CGFloat
    /// From a line's top to its baseline.
    let baseline: CGFloat

    init(size: CGFloat, choice: TerminalFontChoice = .jetBrainsMono, scale: CGFloat = 3) {
        self.size = size
        self.choice = choice
        let displayScale = max(1, scale)
        self.scale = displayScale

        let (reg, bld, itl, bldItl) = Self.loadFaces(size: size, choice: choice)
        self.regular = reg as CTFont
        self.bold = bld as CTFont
        self.italic = itl as CTFont
        self.boldItalic = bldItl as CTFont

        // Snap cell metrics to exact display pixels so glyphs and vector
        // box-drawing primitives align seamlessly on 2x/3x Retina displays.
        let rawAdvance = ("M" as NSString).size(withAttributes: [.font: reg]).width
        cellWidth = floor(rawAdvance * displayScale + 0.5) / displayScale
        lineHeight = ceil(reg.lineHeight * 1.12 * displayScale) / displayScale
        baseline = floor(((lineHeight - reg.lineHeight) / 2 + reg.ascender) * displayScale) / displayScale
    }

    static func == (lhs: TerminalFont, rhs: TerminalFont) -> Bool {
        lhs.size == rhs.size && lhs.choice == rhs.choice && lhs.scale == rhs.scale
    }

    private static func loadFaces(size: CGFloat, choice: TerminalFontChoice) -> (UIFont, UIFont, UIFont, UIFont) {
        func synthesizeItalic(_ font: UIFont) -> UIFont {
            guard let descriptor = font.fontDescriptor.withSymbolicTraits(
                font.fontDescriptor.symbolicTraits.union(.traitItalic)
            ) else { return font }
            return UIFont(descriptor: descriptor, size: size)
        }

        switch choice {
        case .jetBrainsMono:
            if let reg = UIFont(name: "JetBrainsMono-Regular", size: size) {
                let bld = UIFont(name: "JetBrainsMono-Bold", size: size) ?? reg
                let itl = UIFont(name: "JetBrainsMono-Italic", size: size) ?? synthesizeItalic(reg)
                let bldItl = UIFont(name: "JetBrainsMono-BoldItalic", size: size) ?? synthesizeItalic(bld)
                return (reg, bld, itl, bldItl)
            }
            fallthrough
        case .sfMono:
            let reg = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
            let bld = UIFont.monospacedSystemFont(ofSize: size, weight: .bold)
            return (reg, bld, synthesizeItalic(reg), synthesizeItalic(bld))
        case .menlo:
            let reg = UIFont(name: "Menlo-Regular", size: size) ?? UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
            let bld = UIFont(name: "Menlo-Bold", size: size) ?? UIFont.monospacedSystemFont(ofSize: size, weight: .bold)
            let itl = UIFont(name: "Menlo-Italic", size: size) ?? synthesizeItalic(reg)
            let bldItl = UIFont(name: "Menlo-BoldItalic", size: size) ?? synthesizeItalic(bld)
            return (reg, bld, itl, bldItl)
        }
    }

    func face(bold: Bool, italic: Bool) -> CTFont {
        bold ? (italic ? boldItalic : self.bold) : (italic ? self.italic : regular)
    }

    /// The terminal size that fits `space`.
    func grid(for space: CGSize) -> (rows: Int, columns: Int) {
        let columns = max(10, Int((space.width - 2 * TerminalView.margin) / cellWidth))
        let rows = max(2, Int(space.height / lineHeight))
        return (rows, columns)
    }
}

/// An agent's terminal: scrollback above, the screen at the bottom. It
/// follows the bottom unless you scroll up; tap it to type.
struct TerminalView: View {
    static let margin: CGFloat = 8

    let host: HostModel
    let id: String
    /// Typing went to the terminal, or stopped.
    var onTyping: (Bool) -> Void = { _ in }
    /// The strip's message button.
    var onMessage: () -> Void = {}
    /// Bumped to take the keyboard.
    var typeRequest = 0

    @Environment(ConfigModel.self) private var config
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("terminalFontChoice") private var fontChoiceRaw = TerminalFontChoice.jetBrainsMono.rawValue
    @AppStorage("terminalThemeChoice") private var themeChoiceRaw = TerminalThemeChoice.auto.rawValue
    @State private var following = true
    @State private var jump = 0
    @State private var loaded = false
    @State private var showingPhotoPicker = false
    @State private var pickedPhotos: [PhotosPickerItem] = []
    @State private var uploadingImage = false
    @State private var uploadError: String?

    private var fontChoice: TerminalFontChoice {
        TerminalFontChoice(rawValue: fontChoiceRaw) ?? .jetBrainsMono
    }

    private var themeChoice: TerminalThemeChoice {
        TerminalThemeChoice(rawValue: themeChoiceRaw) ?? .auto
    }

    private var resolvedTheme: TerminalTheme {
        TerminalTheme.of(colorScheme, choice: themeChoice)
    }

    var body: some View {
        // Screen changes go straight to the terminal, not through here.
        TerminalSurfaceView(
            host: host, id: id, theme: resolvedTheme, fontSize: config.fontSize,
            fontChoice: fontChoice, jump: jump, typeRequest: typeRequest,
            onFollowing: { following = $0 },
            onLoaded: { loaded = true },
            onZoom: { scale in config.fontSize = min(22, max(8, (config.fontSize * scale).rounded())) },
            onTyping: onTyping,
            onMessage: onMessage,
            onAttachImage: { showingPhotoPicker = true },
            onPasteImages: { images in upload(images: images) },
            onPasteImageProviders: { providers in upload(providers: providers) })
            .overlay(alignment: .bottomTrailing) {
                if !following {
                    Button {
                        jump += 1
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.body.weight(.semibold))
                            .padding(10)
                            .background(.regularMaterial, in: Circle())
                    }
                    .padding(12)
                    .accessibilityLabel("Jump to bottom")
                }
            }
            .overlay {
                if !loaded || uploadingImage {
                    ProgressView()
                        .tint(resolvedTheme.isDark ? .white : nil)
                }
            }
            .background(Color(uiColor: resolvedTheme.background))
            .photosPicker(
                isPresented: $showingPhotoPicker,
                selection: $pickedPhotos,
                maxSelectionCount: PendingImageAttachment.maxPerMessage,
                matching: .any(of: [.images, .videos])
            )
            .onChange(of: pickedPhotos) { _, items in
                guard !items.isEmpty else { return }
                let batch = Array(items.prefix(PendingImageAttachment.maxPerMessage))
                pickedPhotos = []
                Task {
                    var prepared: [PendingImageAttachment] = []
                    for item in batch {
                        if let ready = await PendingImageAttachment.loadPickedItem(item) {
                            prepared.append(ready)
                        }
                    }
                    await uploadPrepared(prepared)
                }
            }
            .alert("Couldn't upload attachment", isPresented: Binding(
                get: { uploadError != nil },
                set: { if !$0 { uploadError = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(uploadError ?? "")
            }
            .onDisappear { host.detach(id) }
    }

    private func upload(images: [UIImage]) {
        let batch = Array(images.prefix(PendingImageAttachment.maxPerMessage))
        guard !batch.isEmpty else { return }
        Task {
            let prepared = await Task.detached(priority: .userInitiated) {
                batch.compactMap { PendingImageAttachment.prepare(from: $0) }
            }.value
            await uploadPrepared(prepared)
        }
    }

    private func upload(providers: [NSItemProvider]) {
        let batch = Array(providers.prefix(PendingImageAttachment.maxPerMessage))
        guard !batch.isEmpty else { return }
        Task {
            var prepared: [PendingImageAttachment] = []
            for provider in batch {
                if let ready = await PendingImageAttachment.loadPrepared(from: provider) {
                    prepared.append(ready)
                }
            }
            await uploadPrepared(prepared)
        }
    }

    @MainActor
    private func uploadPrepared(_ prepared: [PendingImageAttachment]) async {
        guard !prepared.isEmpty else { return }
        uploadingImage = true
        defer { uploadingImage = false }
        do {
            for (index, item) in prepared.enumerated() {
                if index > 0 {
                    host.paste(id, " ")
                    try? await Task.sleep(for: .milliseconds(40))
                }
                let path = try await host.uploadMedia(item, pasteToAgent: id)
                UploadedImageCache.shared.store(item.thumbnail, forRemotePath: path)
                if item.isVideo, let localURL = item.fileURL {
                    UploadedImageCache.shared.storeVideo(from: localURL, forRemotePath: path)
                }
                if index + 1 < prepared.count {
                    try? await Task.sleep(for: .milliseconds(90))
                }
            }
        } catch {
            uploadError = error.localizedDescription
        }
    }
}

/// The UIKit terminal, for SwiftUI.
private struct TerminalSurfaceView: UIViewRepresentable {
    let host: HostModel
    let id: String
    let theme: TerminalTheme
    let fontSize: Double
    let fontChoice: TerminalFontChoice
    let jump: Int
    let typeRequest: Int
    let onFollowing: (Bool) -> Void
    let onLoaded: () -> Void
    let onZoom: (CGFloat) -> Void
    let onTyping: (Bool) -> Void
    let onMessage: () -> Void
    let onAttachImage: () -> Void
    let onPasteImages: ([UIImage]) -> Void
    let onPasteImageProviders: ([NSItemProvider]) -> Void

    final class Coordinator {
        var host: HostModel?
        var id = ""
        var jump = 0
        var typeRequest = 0
        var resize: Task<Void, Never>?
        var attached = false
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> TerminalSurface {
        let surface = TerminalSurface()
        let coordinator = context.coordinator
        coordinator.host = host
        coordinator.id = id
        coordinator.jump = jump
        coordinator.typeRequest = typeRequest
        let host = host, id = id
        surface.screenOf = { host.screen(id) }
        host.watchScreen(id) { [weak surface] in surface?.scheduleRender() }
        return surface
    }

    func updateUIView(_ surface: TerminalSurface, context: Context) {
        let coordinator = context.coordinator
        let host = host, id = id
        surface.onGrid = { rows, columns in
            // Attaches at once the first time, then settles quickly (~80ms) so
            // keyboard open/close snaps cleanly without sending a resize storm.
            coordinator.resize?.cancel()
            if !coordinator.attached {
                coordinator.attached = true
                host.attach(id, rows: rows, columns: columns)
                return
            }
            coordinator.resize = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(80))
                guard !Task.isCancelled else { return }
                host.attach(id, rows: rows, columns: columns)
            }
        }
        surface.onKey = { key, modifiers in host.key(id, key, modifiers) }
        surface.onCharacter = { scalar, modifiers in host.character(id, scalar, modifiers) }
        surface.onRaw = { bytes in host.raw(id, bytes) }
        surface.onPaste = { text in host.paste(id, text) }
        // These change SwiftUI state, which mustn't happen mid-update.
        let onFollowing = onFollowing, onTyping = onTyping
        surface.onFollowing = { value in DispatchQueue.main.async { onFollowing(value) } }
        surface.onTyping = { value in DispatchQueue.main.async { onTyping(value) } }
        let onLoaded = onLoaded
        surface.onLoaded = { DispatchQueue.main.async { onLoaded() } }
        surface.onZoom = onZoom
        surface.onMessage = onMessage
        surface.onAttachImage = onAttachImage
        surface.onPasteImages = onPasteImages
        surface.onPasteImageProviders = onPasteImageProviders
        surface.configure(theme: theme, fontSize: CGFloat(fontSize), fontChoice: fontChoice)
        if jump != coordinator.jump {
            coordinator.jump = jump
            surface.scrollToBottom(animated: true)
        }
        if typeRequest != coordinator.typeRequest {
            coordinator.typeRequest = typeRequest
            DispatchQueue.main.async { surface.becomeFirstResponder() }
        }
    }

    static func dismantleUIView(_ surface: TerminalSurface, coordinator: Coordinator) {
        coordinator.resize?.cancel()
        coordinator.host?.watchScreen(coordinator.id, nil)
        surface.stopDisplayLink()
        surface.resignFirstResponder()
    }
}

/// Scrolls through the terminal's lines and takes the keyboard. Each line in
/// view is a pooled `LineView` keyed by O(1) line version; screen updates
/// coalesce onto the display refresh (`CADisplayLink`) for zero-lag typing and
/// silky 60/120 Hz scrolling.
final class TerminalSurface: UIScrollView, UIKeyInput {
    var onGrid: ((Int, Int) -> Void)?
    var onKey: ((Key, Modifiers) -> Void)?
    var onCharacter: ((Unicode.Scalar, Modifiers) -> Void)?
    var onRaw: (([UInt8]) -> Void)?
    var onPaste: ((String) -> Void)?
    var onFollowing: ((Bool) -> Void)?
    var onLoaded: (() -> Void)?
    /// Where the screen is: the connection may make a new one.
    var screenOf: () -> Screen? = { nil }
    var onZoom: ((CGFloat) -> Void)?
    var onTyping: ((Bool) -> Void)?
    var onMessage: (() -> Void)?
    var onAttachImage: (() -> Void)?
    var onPasteImages: (([UIImage]) -> Void)?
    var onPasteImageProviders: (([NSItemProvider]) -> Void)?

    private var screen: Screen?
    private var theme = TerminalTheme.midnight
    private var font = TerminalFont(size: 13)
    /// The views of the lines in view, by line, and ones not in use.
    private var lineViews: [Int: LineView] = [:]
    private var spare: [LineView] = []
    private lazy var strip = KeyStrip(surface: self)
    private var grid: (rows: Int, columns: Int)?
    private var following = true
    private var lineCount = 0
    private var styled = false
    private var loaded = false
    private var needsRender = false
    private var isAdjustingOffset = false
    private var displayLink: CADisplayLink?

    /// Sticky Ctrl from the strip: `.armed` applies to the next key, `.locked` stays on.
    var controlState: ModifierLatch = .off {
        didSet { strip.controlState = controlState }
    }

    /// Sticky Alt/Meta from the strip: `.armed` applies to the next key, `.locked` stays on.
    var altState: ModifierLatch = .off {
        didSet { strip.altState = altState }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentInsetAdjustmentBehavior = .never
        alwaysBounceVertical = true
        showsHorizontalScrollIndicator = false
        keyboardDismissMode = .interactive
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:))))
        addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(longPressed(_:))))
        isAccessibilityElement = true
        accessibilityLabel = "Terminal"
        accessibilityTraits = .allowsDirectInteraction
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            stopDisplayLink()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil && needsRender {
            ensureDisplayLink()
            displayLink?.isPaused = false
        }
    }

    func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    private func ensureDisplayLink() {
        guard displayLink == nil, window != nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(renderTick))
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    func configure(theme: TerminalTheme, fontSize: CGFloat, fontChoice: TerminalFontChoice) {
        let displayScale = window?.screen.scale ?? traitCollection.displayScale
        let nextFont = TerminalFont(size: fontSize, choice: fontChoice, scale: max(1, displayScale))
        guard !styled || self.theme != theme || font != nextFont else { return }
        styled = true
        self.theme = theme
        font = nextFont
        // Every line is laid out again.
        for view in lineViews.values {
            view.renderedKey = nil
            view.painted = nil
        }
        backgroundColor = theme.background
        indicatorStyle = theme.isDark ? .white : .black
        keyboardAppearance = theme.isDark ? .dark : .light
        strip.applyTheme(theme)
        setNeedsLayout()
        screenChanged()
    }

    /// Coalesces rapid bursts of screen updates onto the next vsync frame.
    func scheduleRender() {
        if !loaded, screenOf()?.hasContent == true {
            // Render the very first snapshot immediately with zero frame wait.
            screenChanged()
            return
        }
        needsRender = true
        ensureDisplayLink()
        displayLink?.isPaused = false
    }

    @objc private func renderTick() {
        guard needsRender else {
            displayLink?.isPaused = true
            return
        }
        needsRender = false
        displayLink?.isPaused = true
        screenChanged()
    }

    /// The screen changed: catch up with it immediately.
    func screenChanged() {
        screen = screenOf()
        if !loaded, screen?.hasContent == true {
            loaded = true
            onLoaded?()
        }
        refresh()
    }

    /// Sizes the scroll content to the screen's lines, sticks to the bottom if
    /// following, and repaints only rows whose lineVersion or cursor changed.
    private func refresh() {
        let count = screen?.lineCount ?? 0
        let height = CGFloat(count) * font.lineHeight
        if count != lineCount || contentSize.height != height || contentSize.width != bounds.width {
            lineCount = count
            contentSize = CGSize(width: bounds.width, height: height)
            // Short of a screenful, the lines sit at the bottom.
            contentInset.top = max(0, bounds.height - height)
        }
        if following {
            isAdjustingOffset = true
            scrollToBottom(animated: false)
            isAdjustingOffset = false
        }
        placeLines()
    }

    /// Places pooled `LineView`s for visible rows and skips unchanged rows in O(1).
    private func placeLines() {
        let height = font.lineHeight
        var range: ClosedRange<Int>?
        if let screen, screen.lineCount > 0, bounds.height > 0 {
            let first = max(0, Int(floor(contentOffset.y / height)))
            let last = min(screen.lineCount - 1, Int(floor((contentOffset.y + bounds.height) / height)))
            if first <= last { range = first...last }
        }
        for (index, view) in lineViews where range?.contains(index) != true {
            view.isHidden = true
            view.painted = nil
            view.renderedKey = nil
            spare.append(view)
            lineViews[index] = nil
        }
        guard let screen, let range else { return }
        let screenID = ObjectIdentifier(screen)
        let cursorLine = screen.scrollback.count + screen.cursorRow
        for index in range {
            let view: LineView
            if let existing = lineViews[index] {
                view = existing
            } else {
                view = spare.popLast() ?? {
                    let made = LineView()
                    // Under the scroll indicators.
                    insertSubview(made, at: 0)
                    return made
                }()
                view.isHidden = false
                lineViews[index] = view
            }
            let frame = CGRect(x: 0, y: CGFloat(index) * height, width: bounds.width, height: height)
            if view.frame != frame { view.frame = frame }
            if view.backgroundColor != theme.background { view.backgroundColor = theme.background }
            view.font = font

            let cursor = screen.cursorVisible && index == cursorLine ? screen.cursorColumn : nil
            let key = LineRenderKey(screenID: screenID, lineVersion: screen.lineVersion(index), cursor: cursor)
            if view.renderedKey == key { continue }
            view.renderedKey = key
            let cells = screen.line(index)
            view.painted = PaintedLine(cells: cells, cursor: cursor, theme: theme, font: font)
        }
    }

    func scrollToBottom(animated: Bool) {
        let bottom = max(-contentInset.top, contentSize.height - bounds.height)
        if contentOffset.y != bottom { setContentOffset(CGPoint(x: 0, y: bottom), animated: animated) }
        if !following {
            following = true
            onFollowing?(true)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.width > 0, bounds.height > 0 {
            let fits = font.grid(for: bounds.size)
            if grid == nil || grid! != fits {
                grid = fits
                onGrid?(fits.rows, fits.columns)
            }
            if contentSize.width != bounds.width || contentInset.top != max(0, bounds.height - contentSize.height) {
                refresh()
            }
        }
        if !isAdjustingOffset {
            placeLines()
        }

        let bottom = max(-contentInset.top, contentSize.height - bounds.height)
        let atBottom = contentOffset.y >= bottom - font.lineHeight / 2
        // Only scrolling by hand lets go of the bottom.
        if atBottom != following, isTracking || isDecelerating || atBottom {
            following = atBottom
            onFollowing?(atBottom)
        }
    }

    @objc private func tapped() {
        if !isFirstResponder { becomeFirstResponder() }
    }

    @objc private func pinched(_ pinch: UIPinchGestureRecognizer) {
        if pinch.state == .ended { onZoom?(pinch.scale) }
    }

    @objc private func longPressed(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        let feedback = UIImpactFeedbackGenerator(style: .medium)
        feedback.impactOccurred()

        let sheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        if UIPasteboard.general.hasStrings || UIPasteboard.general.hasImages {
            sheet.addAction(UIAlertAction(title: "Paste", style: .default) { [weak self] _ in
                self?.pasteClipboard()
            })
        }
        sheet.addAction(UIAlertAction(title: "Copy visible screen", style: .default) { [weak self] _ in
            if let text = self?.screen?.screenText {
                UIPasteboard.general.string = text
            }
        })
        sheet.addAction(UIAlertAction(title: "Copy full scrollback", style: .default) { [weak self] _ in
            if let text = self?.screen?.text {
                UIPasteboard.general.string = text
            }
        })
        sheet.addAction(UIAlertAction(title: "Attach photo", style: .default) { [weak self] _ in
            self?.attachImage()
        })
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))

        if let popover = sheet.popoverPresentationController {
            let point = gesture.location(in: self)
            popover.sourceView = self
            popover.sourceRect = CGRect(origin: point, size: CGSize(width: 1, height: 1))
        }
        nearestViewController()?.present(sheet, animated: true)
    }

    private func nearestViewController() -> UIViewController? {
        var responder: UIResponder? = self
        while let current = responder {
            if let vc = current as? UIViewController { return vc }
            responder = current.next
        }
        return nil
    }

    override var accessibilityValue: String? {
        get { screen?.screenText }
        set {}
    }

    // MARK: The keyboard

    override var canBecomeFirstResponder: Bool { true }
    override var inputAccessoryView: UIView? { strip }

    @discardableResult
    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { onTyping?(true) }
        return became
    }

    @discardableResult
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            controlState = .off
            altState = .off
            onTyping?(false)
        }
        return resigned
    }

    // Plain keys: no corrections, capitals or smart quotes.
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardType: UIKeyboardType = .asciiCapable
    var keyboardAppearance: UIKeyboardAppearance = .dark
    var returnKeyType: UIReturnKeyType = .default

    var hasText: Bool { true }

    private func consumeStickyModifiers(_ base: Modifiers = []) -> Modifiers {
        var mods = base
        if controlState.isActive {
            mods.insert(.control)
            if controlState == .armed { controlState = .off }
        }
        if altState.isActive {
            mods.insert(.alt)
            if altState == .armed { altState = .off }
        }
        return mods
    }

    func insertText(_ text: String) {
        // Fast path: multi-character plain text (e.g. QuickPath swipe typing or
        // dictation) goes in ONE single CBOR/SSH packet instead of N frames.
        if !controlState.isActive && !altState.isActive,
           text.unicodeScalars.count > 1,
           !text.contains("\n"), !text.contains("\r") {
            onRaw?(Array(text.utf8))
            return
        }
        for scalar in text.unicodeScalars {
            if scalar == "\n" || scalar == "\r" {
                send(.enter)
            } else {
                let mods = consumeStickyModifiers()
                onCharacter?(scalar, mods)
            }
        }
    }

    func insertDirectCharacter(_ scalar: Unicode.Scalar) {
        let mods = consumeStickyModifiers()
        onCharacter?(scalar, mods)
    }

    func deleteBackward() { send(.backspace) }

    func send(_ key: Key, _ modifiers: Modifiers = []) {
        let mods = consumeStickyModifiers(modifiers)
        onKey?(key, mods)
    }

    func character(_ scalar: Unicode.Scalar, _ modifiers: Modifiers) {
        if controlState == .armed { controlState = .off }
        if altState == .armed { altState = .off }
        onCharacter?(scalar, modifiers)
    }

    func pasteClipboard() {
        if PendingImageAttachment.clipboardHasSupportedMedia {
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
        if let text = UIPasteboard.general.string, !text.isEmpty {
            onPaste?(text)
        }
    }

    func attachImage() {
        onAttachImage?()
    }

    func message() {
        resignFirstResponder()
        onMessage?()
    }

    // A hardware keyboard: what UIKeyInput doesn't see.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            guard let key = press.key else { continue }
            // Cmd+V pastes clipboard text or image directly into the terminal.
            if key.modifierFlags.contains(.command), key.charactersIgnoringModifiers.lowercased() == "v" {
                pasteClipboard()
                handled = true
                continue
            }
            var modifiers: Modifiers = []
            if key.modifierFlags.contains(.shift) { modifiers.insert(.shift) }
            if key.modifierFlags.contains(.alternate) { modifiers.insert(.alt) }
            if key.modifierFlags.contains(.control) { modifiers.insert(.control) }
            if let special = KeyStrip.hardwareKeys[key.keyCode] {
                onKey?(special, modifiers)
                handled = true
            } else if modifiers.contains(.control) || modifiers.contains(.alt),
                      let scalar = key.charactersIgnoringModifiers.unicodeScalars.first {
                onCharacter?(scalar, modifiers)
                handled = true
            }
        }
        if !handled { super.pressesBegan(presses, with: event) }
    }
}

private struct LineRenderKey: Equatable {
    let screenID: ObjectIdentifier
    let lineVersion: Int
    let cursor: Int?
}

/// One line of the terminal, drawn whole whenever its lineVersion or cursor changes.
private final class LineView: UIView {
    var font = TerminalFont(size: 13)
    var renderedKey: LineRenderKey?
    var painted: PaintedLine? {
        didSet { setNeedsDisplay() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        context.setFillColor((backgroundColor ?? .black).cgColor)
        context.fill(bounds)
        painted?.draw(in: context, x: TerminalView.margin, y: 0, font: font)
    }
}

/// One line, ready to draw: its backgrounds, crisp vector box/block primitives,
/// its CoreText glyphs on the grid, and its underlines and strikes.
private struct PaintedLine {
    struct Glyphs {
        var font: CTFont
        var color: CGColor
        var glyphs: [CGGlyph]
        var positions: [CGPoint]
    }

    struct Span {
        var from: Int
        var to: Int
        var color: CGColor
    }

    struct VectorCell {
        var column: Int
        var scalar: UInt32
        var color: CGColor
    }

    private var backgrounds: [Span] = []
    private var underlines: [Span] = []
    private var strikes: [Span] = []
    private var vectors: [VectorCell] = []
    private var glyphs: [Glyphs] = []

    init(cells: Line, cursor: Int?, theme: TerminalTheme, font: TerminalFont) {
        var index = 0
        while index < cells.count {
            let first = cells[index]
            if first.isContinuation {
                index += 1
                continue
            }
            // A run of cells that look alike; the cursor's cell, and a wide
            // character, are runs of their own.
            var end = index + 1
            if cursor != index && first.width < 2 {
                while end < cells.count, end != cursor, cells[end].width < 2,
                      cells[end].isContinuation || cells[end].looksLike(first) {
                    end += 1
                }
            } else if first.width == 2 {
                end = min(cells.count, index + 2)
            }
            add(cells[index..<end], from: index, look: first, isCursor: cursor == index, theme: theme, font: font)
            index = end
        }
        // The cursor past the end of what's written.
        if let cursor, cursor >= cells.count {
            backgrounds.append(Span(from: cursor, to: cursor + 1, color: theme.cursor.cgColor))
        }
    }

    private mutating func add(_ run: ArraySlice<Cell>, from column: Int, look: Cell, isCursor: Bool,
                              theme: TerminalTheme, font: TerminalFont) {
        let a = look.attributes
        var foreground = theme.color(look.foreground)
        var background = theme.color(look.background)
        if look.foreground == .defaultBackground { foreground = theme.background }
        if look.background == .defaultForeground { background = theme.foreground }
        if a.reverse { swap(&foreground, &background) }
        if isCursor {
            background = theme.cursor
            foreground = theme.background
        }
        let to = column + run.count
        if background != theme.background {
            backgrounds.append(Span(from: column, to: to, color: background.cgColor))
        }
        if a.conceal { return }
        let color = foreground.cgColor
        if a.underline != 0 { underlines.append(Span(from: column, to: to, color: color)) }
        if a.strike { strikes.append(Span(from: column, to: to, color: color)) }

        // Separate crisp vector block/box-drawing cells from text runs so
        // pixel art (e.g. Antigravity logo) and TUI dividers have zero seams.
        var text = ""
        var columnOf: [Int] = []
        for (offset, cell) in run.enumerated() where !cell.isContinuation && !cell.text.isEmpty {
            let scalars = cell.text.unicodeScalars
            if scalars.count == 1, let first = scalars.first, Self.isVectorGlyph(first.value) {
                vectors.append(VectorCell(column: column + offset, scalar: first.value, color: color))
            } else {
                text += cell.text
                columnOf += Array(repeating: column + offset, count: cell.text.utf16.count)
            }
        }
        guard !text.isEmpty else { return }

        let face = font.face(bold: a.bold, italic: a.italic)
        let attributed = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): face,
        ])
        let line = CTLineCreateWithAttributedString(attributed)
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            let attributes = CTRunGetAttributes(run) as NSDictionary
            let runFont = attributes[kCTFontAttributeName as String].map { $0 as! CTFont } ?? face
            var ids = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            var indices = [CFIndex](repeating: 0, count: count)
            CTRunGetGlyphs(run, CFRange(location: 0, length: count), &ids)
            CTRunGetPositions(run, CFRange(location: 0, length: count), &positions)
            CTRunGetStringIndices(run, CFRange(location: 0, length: count), &indices)
            // Each glyph goes to its cell's column; marks that share a cell
            // keep their offset from the cell's first glyph.
            var cellStart: [Int: CGFloat] = [:]
            for i in 0..<count {
                let at = columnOf[min(max(0, indices[i]), columnOf.count - 1)]
                let start = cellStart[at] ?? positions[i].x
                cellStart[at] = start
                positions[i] = CGPoint(x: CGFloat(at) * font.cellWidth + positions[i].x - start, y: 0)
            }
            glyphs.append(Glyphs(font: runFont, color: color, glyphs: ids, positions: positions))
        }
    }

    func draw(in context: CGContext, x: CGFloat, y: CGFloat, font: TerminalFont) {
        let width = font.cellWidth
        let height = font.lineHeight
        for span in backgrounds {
            context.setFillColor(span.color)
            context.fill(CGRect(x: x + CGFloat(span.from) * width, y: y, width: CGFloat(span.to - span.from) * width,
                                height: height))
        }
        let thickness = max(1, (font.size / 14).rounded())
        for span in underlines {
            context.setFillColor(span.color)
            context.fill(CGRect(x: x + CGFloat(span.from) * width, y: y + font.baseline + thickness,
                                width: CGFloat(span.to - span.from) * width, height: thickness))
        }
        if !vectors.isEmpty {
            for cell in vectors {
                let rect = CGRect(x: x + CGFloat(cell.column) * width, y: y, width: width, height: height)
                Self.drawVectorGlyph(cell.scalar, in: context, rect: rect, color: cell.color, scale: font.scale)
            }
        }
        if !glyphs.isEmpty {
            context.saveGState()
            context.translateBy(x: x, y: y + font.baseline)
            context.scaleBy(x: 1, y: -1)
            context.textMatrix = .identity
            for run in glyphs {
                context.setFillColor(run.color)
                run.positions.withUnsafeBufferPointer { positions in
                    run.glyphs.withUnsafeBufferPointer { ids in
                        CTFontDrawGlyphs(run.font, ids.baseAddress!, positions.baseAddress!, run.glyphs.count, context)
                    }
                }
            }
            context.restoreGState()
        }
        drawStrikes(in: context, x: x, y: y, font: font)
    }

    private func drawStrikes(in context: CGContext, x: CGFloat, y: CGFloat, font: TerminalFont) {
        let thickness = max(1, (font.size / 14).rounded())
        for span in strikes {
            context.setFillColor(span.color)
            context.fill(CGRect(x: x + CGFloat(span.from) * font.cellWidth, y: y + font.lineHeight / 2,
                                width: CGFloat(span.to - span.from) * font.cellWidth, height: thickness))
        }
    }

    // MARK: Crisp Vector Box-Drawing & Block Elements

    /// Returns true for Block Elements (U+2580..U+259F) and common Box-Drawing
    /// characters (light/heavy/rounded/double lines, corners, tees, crosses)
    /// that look noticeably sharper when drawn edge-to-edge in CoreGraphics.
    private static func isVectorGlyph(_ v: UInt32) -> Bool {
        if (0x2580...0x259F).contains(v) { return true }
        return boxSegments(for: v) != nil
    }

    private struct BoxSegments {
        // 0 = none, 1 = light, 2 = heavy, 3 = double
        var left: UInt8 = 0
        var right: UInt8 = 0
        var up: UInt8 = 0
        var down: UInt8 = 0
        var rounded: Bool = false
    }

    private static func boxSegments(for v: UInt32) -> BoxSegments? {
        switch v {
        case 0x2500: return BoxSegments(left: 1, right: 1) // ─
        case 0x2501: return BoxSegments(left: 2, right: 2) // ━
        case 0x2502: return BoxSegments(up: 1, down: 1) // │
        case 0x2503: return BoxSegments(up: 2, down: 2) // ┃
        case 0x250C: return BoxSegments(right: 1, down: 1) // ┌
        case 0x250F: return BoxSegments(right: 2, down: 2) // ┏
        case 0x2510: return BoxSegments(left: 1, down: 1) // ┐
        case 0x2513: return BoxSegments(left: 2, down: 2) // ┓
        case 0x2514: return BoxSegments(right: 1, up: 1) // └
        case 0x2517: return BoxSegments(right: 2, up: 2) // ┗
        case 0x2518: return BoxSegments(left: 1, up: 1) // ┘
        case 0x251B: return BoxSegments(left: 2, up: 2) // ┛
        case 0x251C: return BoxSegments(right: 1, up: 1, down: 1) // ├
        case 0x2523: return BoxSegments(right: 2, up: 2, down: 2) // ┣
        case 0x2524: return BoxSegments(left: 1, up: 1, down: 1) // ┤
        case 0x252B: return BoxSegments(left: 2, up: 2, down: 2) // ┫
        case 0x252C: return BoxSegments(left: 1, right: 1, down: 1) // ┬
        case 0x2533: return BoxSegments(left: 2, right: 2, down: 2) // ┳
        case 0x2534: return BoxSegments(left: 1, right: 1, up: 1) // ┴
        case 0x253B: return BoxSegments(left: 2, right: 2, up: 2) // ┻
        case 0x253C: return BoxSegments(left: 1, right: 1, up: 1, down: 1) // ┼
        case 0x254B: return BoxSegments(left: 2, right: 2, up: 2, down: 2) // ╋
        case 0x2550: return BoxSegments(left: 3, right: 3) // ═
        case 0x2551: return BoxSegments(up: 3, down: 3) // ║
        case 0x256D: return BoxSegments(right: 1, down: 1, rounded: true) // ╭
        case 0x256E: return BoxSegments(left: 1, down: 1, rounded: true) // ╮
        case 0x256F: return BoxSegments(left: 1, up: 1, rounded: true) // ╯
        case 0x2570: return BoxSegments(right: 1, up: 1, rounded: true) // ╰
        case 0x2574: return BoxSegments(left: 1) // ╴
        case 0x2575: return BoxSegments(up: 1) // ╵
        case 0x2576: return BoxSegments(right: 1) // ╶
        case 0x2577: return BoxSegments(down: 1) // ╷
        case 0x2578: return BoxSegments(left: 2) // ╸
        case 0x2579: return BoxSegments(up: 2) // ╹
        case 0x257A: return BoxSegments(right: 2) // ╺
        case 0x257B: return BoxSegments(down: 2) // ╻
        default: return nil
        }
    }

    private static func drawVectorGlyph(_ v: UInt32, in ctx: CGContext, rect: CGRect, color: CGColor, scale: CGFloat) {
        let x = rect.origin.x
        let y = rect.origin.y
        let w = rect.width
        let h = rect.height

        if (0x2580...0x259F).contains(v) {
            ctx.setFillColor(color)
            switch v {
            case 0x2580: // ▀ upper half
                ctx.fill(CGRect(x: x, y: y, width: w, height: h / 2))
            case 0x2581...0x2588: // ▁..█ lower 1/8..8/8
                let frac = CGFloat(v - 0x2580) / 8.0
                let bh = h * frac
                ctx.fill(CGRect(x: x, y: y + h - bh, width: w, height: bh))
            case 0x2589...0x258F: // ▉..▏ left 7/8..1/8
                let frac = CGFloat(0x2590 - v) / 8.0
                ctx.fill(CGRect(x: x, y: y, width: w * frac, height: h))
            case 0x2590: // ▐ right half
                ctx.fill(CGRect(x: x + w / 2, y: y, width: w / 2, height: h))
            case 0x2591: // ░ light shade
                ctx.setFillColor(color.copy(alpha: 0.25) ?? color)
                ctx.fill(rect)
            case 0x2592: // ▒ medium shade
                ctx.setFillColor(color.copy(alpha: 0.5) ?? color)
                ctx.fill(rect)
            case 0x2593: // ▓ dark shade
                ctx.setFillColor(color.copy(alpha: 0.75) ?? color)
                ctx.fill(rect)
            case 0x2594: // ▔ upper 1/8
                ctx.fill(CGRect(x: x, y: y, width: w, height: h / 8.0))
            case 0x2595: // ▕ right 1/8
                let bw = w / 8.0
                ctx.fill(CGRect(x: x + w - bw, y: y, width: bw, height: h))
            default:
                // Quadrant blocks ▖ (0x2596) .. ▟ (0x259F): bits [UL, UR, LL, LR]
                let mask: UInt8
                switch v {
                case 0x2596: mask = 0b0010 // LL
                case 0x2597: mask = 0b0001 // LR
                case 0x2598: mask = 0b1000 // UL
                case 0x2599: mask = 0b1011 // UL LL LR
                case 0x259A: mask = 0b1001 // UL LR
                case 0x259B: mask = 0b1110 // UL UR LL
                case 0x259C: mask = 0b1101 // UL UR LR
                case 0x259D: mask = 0b0100 // UR
                case 0x259E: mask = 0b0110 // UR LL
                case 0x259F: mask = 0b0111 // UR LL LR
                default: mask = 0
                }
                let hw = w / 2, hh = h / 2
                if mask & 0b1000 != 0 { ctx.fill(CGRect(x: x, y: y, width: hw, height: hh)) }
                if mask & 0b0100 != 0 { ctx.fill(CGRect(x: x + hw, y: y, width: w - hw, height: hh)) }
                if mask & 0b0010 != 0 { ctx.fill(CGRect(x: x, y: y + hh, width: hw, height: h - hh)) }
                if mask & 0b0001 != 0 { ctx.fill(CGRect(x: x + hw, y: y + hh, width: w - hw, height: h - hh)) }
            }
            return
        }

        guard let seg = boxSegments(for: v) else { return }
        let px = 1.0 / max(1, scale)
        let light = max(px * 2, floor((h * 0.075) * scale) / scale)
        let heavy = light * 1.85
        let cx = floor((x + w / 2) * scale) / scale
        let cy = floor((y + h / 2) * scale) / scale

        if seg.rounded {
            ctx.saveGState()
            ctx.setStrokeColor(color)
            ctx.setLineWidth(light)
            ctx.setLineCap(.butt)
            let radius = min(w, h) * 0.45
            let path = CGMutablePath()
            if seg.right > 0 && seg.down > 0 { // ╭
                path.move(to: CGPoint(x: x + w, y: cy))
                path.addArc(tangent1End: CGPoint(x: cx, y: cy), tangent2End: CGPoint(x: cx, y: y + h), radius: radius)
                path.addLine(to: CGPoint(x: cx, y: y + h))
            } else if seg.left > 0 && seg.down > 0 { // ╮
                path.move(to: CGPoint(x: x, y: cy))
                path.addArc(tangent1End: CGPoint(x: cx, y: cy), tangent2End: CGPoint(x: cx, y: y + h), radius: radius)
                path.addLine(to: CGPoint(x: cx, y: y + h))
            } else if seg.left > 0 && seg.up > 0 { // ╯
                path.move(to: CGPoint(x: x, y: cy))
                path.addArc(tangent1End: CGPoint(x: cx, y: cy), tangent2End: CGPoint(x: cx, y: y), radius: radius)
                path.addLine(to: CGPoint(x: cx, y: y))
            } else if seg.right > 0 && seg.up > 0 { // ╰
                path.move(to: CGPoint(x: x + w, y: cy))
                path.addArc(tangent1End: CGPoint(x: cx, y: cy), tangent2End: CGPoint(x: cx, y: y), radius: radius)
                path.addLine(to: CGPoint(x: cx, y: y))
            }
            ctx.addPath(path)
            ctx.strokePath()
            ctx.restoreGState()
            return
        }

        ctx.setFillColor(color)
        func thickness(_ kind: UInt8) -> CGFloat { kind == 2 ? heavy : light }
        let maxV = max(seg.up, seg.down)
        let maxH = max(seg.left, seg.right)
        let halfV = thickness(maxV) / 2
        let halfH = thickness(maxH) / 2

        if seg.left == 3 && seg.right == 3 {
            let gap = max(light * 1.4, px * 3)
            ctx.fill(CGRect(x: x, y: cy - gap / 2 - light, width: w, height: light))
            ctx.fill(CGRect(x: x, y: cy + gap / 2, width: w, height: light))
            return
        }
        if seg.up == 3 && seg.down == 3 {
            let gap = max(light * 1.4, px * 3)
            ctx.fill(CGRect(x: cx - gap / 2 - light, y: y, width: light, height: h))
            ctx.fill(CGRect(x: cx + gap / 2, y: y, width: light, height: h))
            return
        }

        if seg.left > 0 {
            let t = thickness(seg.left)
            let rightEdge = maxV > 0 ? cx + halfV : cx
            ctx.fill(CGRect(x: x, y: cy - t / 2, width: rightEdge - x, height: t))
        }
        if seg.right > 0 {
            let t = thickness(seg.right)
            let leftEdge = maxV > 0 ? cx - halfV : cx
            ctx.fill(CGRect(x: leftEdge, y: cy - t / 2, width: (x + w) - leftEdge, height: t))
        }
        if seg.up > 0 {
            let t = thickness(seg.up)
            let bottomEdge = maxH > 0 ? cy + halfH : cy
            ctx.fill(CGRect(x: cx - t / 2, y: y, width: t, height: bottomEdge - y))
        }
        if seg.down > 0 {
            let t = thickness(seg.down)
            let topEdge = maxH > 0 ? cy - halfH : cy
            ctx.fill(CGRect(x: cx - t / 2, y: topEdge, width: t, height: (y + h) - topEdge))
        }
    }
}
