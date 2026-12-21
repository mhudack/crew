import CrewKit
import UIKit

/// Sticky modifier state on the mobile key strip: tap once to arm for the next
/// keystroke, double-tap to lock until tapped again.
enum ModifierLatch: Equatable {
    case off
    case armed
    case locked

    var isActive: Bool { self != .off }
}

/// Termius-inspired keyboard accessory strip: dark theme-matched, low-profile,
/// zero clutter, with direct access to Shift+Tab, ?, /, image attach, Esc, Tab,
/// sticky Ctrl/Alt, one-tap Paste, and a toggleable keypad/shortcuts tray
/// (arrows with repeat, ^C/^D/^O/^R/^Z, symbols, dictate, and hide keyboard).
final class KeyStrip: UIInputView, UIInputViewAudioFeedback {
    /// Hardware keys UIKeyInput doesn't pass on.
    static let hardwareKeys: [UIKeyboardHIDUsage: Key] = [
        .keyboardUpArrow: .up, .keyboardDownArrow: .down, .keyboardLeftArrow: .left, .keyboardRightArrow: .right,
        .keyboardEscape: .escape, .keyboardTab: .tab, .keyboardHome: .home, .keyboardEnd: .end,
        .keyboardPageUp: .pageUp, .keyboardPageDown: .pageDown, .keyboardDeleteForward: .delete,
    ]

    private static let primaryHeight: CGFloat = 44
    private static let trayHeight: CGFloat = 42

    private weak var surface: TerminalSurface?
    private let rootStack = UIStackView()
    private let primaryRow = UIStackView()
    private let trayContainer = UIView()
    private let trayScroll = UIScrollView()
    private let trayRow = UIStackView()
    private let topDivider = UIView()
    private let trayDivider = UIView()

    private let controlButton = UIButton(type: .system)
    private let altButton = UIButton(type: .system)
    private let trayToggleButton = UIButton(type: .system)
    private let pasteButton = UIButton(type: .system)
    private var primaryTextButtons: [UIButton] = []
    private var primarySymbolButtons: [UIButton] = []
    private var trayButtons: [UIButton] = []

    private var repeating: Timer?
    private let lightHaptic = UIImpactFeedbackGenerator(style: .light)
    private let mediumHaptic = UIImpactFeedbackGenerator(style: .medium)
    private var lastControlTap: TimeInterval = 0
    private var lastAltTap: TimeInterval = 0
    private var theme: TerminalTheme = .midnight

    var controlState: ModifierLatch = .off {
        didSet { styleModifier(controlButton, title: "ctrl", state: controlState) }
    }

    var altState: ModifierLatch = .off {
        didSet { styleModifier(altButton, title: "alt", state: altState) }
    }

    private(set) var trayExpanded = false {
        didSet {
            guard oldValue != trayExpanded else { return }
            trayContainer.isHidden = !trayExpanded
            trayDivider.isHidden = !trayExpanded
            styleTrayToggle()
            invalidateIntrinsicContentSize()
            let targetHeight = Self.primaryHeight + (trayExpanded ? Self.trayHeight : 0)
            frame.size.height = targetHeight
            surface?.reloadInputViews()
        }
    }

    var enableInputClicksWhenVisible: Bool { true }

    init(surface: TerminalSurface) {
        self.surface = surface
        super.init(frame: CGRect(x: 0, y: 0, width: 390, height: Self.primaryHeight), inputViewStyle: .keyboard)
        autoresizingMask = .flexibleWidth
        allowsSelfSizing = true

        rootStack.axis = .vertical
        rootStack.spacing = 0
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rootStack)

        topDivider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(topDivider)

        NSLayoutConstraint.activate([
            topDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
            topDivider.topAnchor.constraint(equalTo: topAnchor),
            topDivider.heightAnchor.constraint(equalToConstant: 0.5),

            rootStack.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor),
            rootStack.topAnchor.constraint(equalTo: topAnchor),
            rootStack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        buildTray()
        buildPrimaryRow()
        applyTheme(.midnight)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        repeating?.invalidate()
    }

    override var intrinsicContentSize: CGSize {
        let h = Self.primaryHeight + (trayExpanded ? Self.trayHeight : 0)
        return CGSize(width: UIView.noIntrinsicMetric, height: h)
    }

    func applyTheme(_ theme: TerminalTheme) {
        self.theme = theme
        backgroundColor = theme.accessoryBackground
        topDivider.backgroundColor = theme.isDark ? UIColor.white.withAlphaComponent(0.08) : UIColor.black.withAlphaComponent(0.10)
        trayDivider.backgroundColor = theme.isDark ? UIColor.white.withAlphaComponent(0.06) : UIColor.black.withAlphaComponent(0.08)

        for btn in primaryTextButtons {
            btn.tintColor = theme.accessorySymbolColor
            btn.setTitleColor(theme.accessorySymbolColor, for: .normal)
            btn.setTitleColor(theme.accessorySymbolColor.withAlphaComponent(0.5), for: .highlighted)
        }
        for btn in primarySymbolButtons {
            btn.tintColor = theme.accessorySymbolColor
        }
        styleModifier(controlButton, title: "ctrl", state: controlState)
        styleModifier(altButton, title: "alt", state: altState)
        stylePasteButton()
        styleTrayToggle()
        for btn in trayButtons {
            styleTrayKey(btn)
        }
    }

    // MARK: Primary Row

    private func buildPrimaryRow() {
        primaryRow.axis = .horizontal
        primaryRow.alignment = .center
        primaryRow.distribution = .fill
        primaryRow.spacing = 2
        primaryRow.isLayoutMarginsRelativeArrangement = true
        primaryRow.layoutMargins = UIEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        primaryRow.translatesAutoresizingMaskIntoConstraints = false
        primaryRow.heightAnchor.constraint(equalToConstant: Self.primaryHeight).isActive = true

        // 1. shift tab (two-line compact label, matches Termius)
        let shiftTab = makePrimaryTextButton(title: "shift\ntab", label: "Shift Tab", lines: 2, fontSize: 11.5) {
            $0.send(.tab, .shift)
        }
        // 2. ?
        let question = makePrimaryTextButton(title: "?", label: "Question mark", fontSize: 16) {
            $0.insertDirectCharacter("?")
        }
        // 3. /
        let slash = makePrimaryTextButton(title: "/", label: "Slash", fontSize: 16) {
            $0.insertDirectCharacter("/")
        }
        // 4. Attach image (paperclip)
        let attach = makePrimarySymbolButton(symbol: "paperclip", label: "Attach image") {
            $0.attachImage()
        }
        // 5. esc
        let esc = makePrimaryTextButton(title: "esc", label: "Escape", fontSize: 14) {
            $0.send(.escape)
        }
        // 6. tab
        let tab = makePrimaryTextButton(title: "tab", label: "Tab", fontSize: 14) {
            $0.send(.tab)
        }
        // 7. ctrl (tap to arm, double-tap to lock)
        configureModifierButton(controlButton, title: "ctrl", label: "Control") { [weak self] in
            self?.handleModifierTap(isControl: true)
        }
        // 8. alt (tap to arm, double-tap to lock)
        configureModifierButton(altButton, title: "alt", label: "Alt") { [weak self] in
            self?.handleModifierTap(isControl: false)
        }
        // 9. Paste pill
        pasteButton.accessibilityLabel = "Paste"
        pasteButton.addAction(UIAction { [weak self] _ in
            guard let self, let surface = self.surface else { return }
            self.tapFeedback()
            surface.pasteClipboard()
        }, for: .touchUpInside)
        pasteButton.setContentHuggingPriority(.required, for: .horizontal)
        pasteButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        pasteButton.heightAnchor.constraint(equalToConstant: 28).isActive = true

        // 10. Expandable tray toggle (arrows, ^C/^D/^O, symbols, dictate, hide)
        trayToggleButton.accessibilityLabel = "More keys and arrows"
        trayToggleButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.tapFeedback()
            self.trayExpanded.toggle()
        }, for: .touchUpInside)
        trayToggleButton.widthAnchor.constraint(equalToConstant: 34).isActive = true
        trayToggleButton.heightAnchor.constraint(equalToConstant: 32).isActive = true

        let items: [UIView] = [
            shiftTab, question, slash, attach, esc, tab, controlButton, altButton, pasteButton, trayToggleButton,
        ]
        for item in items {
            primaryRow.addArrangedSubview(item)
        }

        // Distribute flexible keys evenly while keeping Paste and grid crisp.
        let flex: [UIButton] = [shiftTab, question, slash, attach, esc, tab, controlButton, altButton]
        for btn in flex {
            btn.heightAnchor.constraint(equalToConstant: 34).isActive = true
            btn.setContentHuggingPriority(.defaultLow, for: .horizontal)
            btn.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        }
        question.widthAnchor.constraint(equalTo: slash.widthAnchor).isActive = true
        esc.widthAnchor.constraint(equalTo: tab.widthAnchor).isActive = true
        controlButton.widthAnchor.constraint(equalTo: altButton.widthAnchor).isActive = true

        rootStack.addArrangedSubview(primaryRow)
    }

    // MARK: Expandable Extra Keys Tray

    private func buildTray() {
        trayContainer.isHidden = true
        trayContainer.translatesAutoresizingMaskIntoConstraints = false
        trayContainer.heightAnchor.constraint(equalToConstant: Self.trayHeight).isActive = true

        trayScroll.showsHorizontalScrollIndicator = false
        trayScroll.alwaysBounceHorizontal = true
        trayScroll.translatesAutoresizingMaskIntoConstraints = false
        trayContainer.addSubview(trayScroll)

        trayRow.axis = .horizontal
        trayRow.alignment = .center
        trayRow.spacing = 6
        trayRow.isLayoutMarginsRelativeArrangement = true
        trayRow.layoutMargins = UIEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        trayRow.translatesAutoresizingMaskIntoConstraints = false
        trayScroll.addSubview(trayRow)

        NSLayoutConstraint.activate([
            trayScroll.leadingAnchor.constraint(equalTo: trayContainer.leadingAnchor),
            trayScroll.trailingAnchor.constraint(equalTo: trayContainer.trailingAnchor),
            trayScroll.topAnchor.constraint(equalTo: trayContainer.topAnchor),
            trayScroll.bottomAnchor.constraint(equalTo: trayContainer.bottomAnchor),

            trayRow.leadingAnchor.constraint(equalTo: trayScroll.contentLayoutGuide.leadingAnchor),
            trayRow.trailingAnchor.constraint(equalTo: trayScroll.contentLayoutGuide.trailingAnchor),
            trayRow.topAnchor.constraint(equalTo: trayScroll.contentLayoutGuide.topAnchor),
            trayRow.bottomAnchor.constraint(equalTo: trayScroll.contentLayoutGuide.bottomAnchor),
            trayRow.heightAnchor.constraint(equalTo: trayScroll.frameLayoutGuide.heightAnchor),
        ])

        // Arrows with key-repeat on hold
        addTrayKey(symbol: "arrow.left", label: "Left", repeats: true) { $0.send(.left) }
        addTrayKey(symbol: "arrow.up", label: "Up", repeats: true) { $0.send(.up) }
        addTrayKey(symbol: "arrow.down", label: "Down", repeats: true) { $0.send(.down) }
        addTrayKey(symbol: "arrow.right", label: "Right", repeats: true) { $0.send(.right) }

        // Common CLI control shortcuts
        addTrayKey(title: "^C", label: "Control C") { $0.character("c", .control) }
        addTrayKey(title: "^D", label: "Control D") { $0.character("d", .control) }
        addTrayKey(title: "^O", label: "Control O") { $0.character("o", .control) }
        addTrayKey(title: "^R", label: "Control R") { $0.character("r", .control) }
        addTrayKey(title: "^L", label: "Control L") { $0.character("l", .control) }
        addTrayKey(title: "^Z", label: "Control Z") { $0.character("z", .control) }

        // Fast shell symbols & navigation
        addTrayKey(title: "|", label: "Pipe") { $0.insertDirectCharacter("|") }
        addTrayKey(title: "~", label: "Tilde") { $0.insertDirectCharacter("~") }
        addTrayKey(title: "-", label: "Dash") { $0.insertDirectCharacter("-") }
        addTrayKey(title: "_", label: "Underscore") { $0.insertDirectCharacter("_") }
        addTrayKey(title: "home", label: "Home") { $0.send(.home) }
        addTrayKey(title: "end", label: "End") { $0.send(.end) }
        addTrayKey(title: "pgup", label: "Page Up") { $0.send(.pageUp) }
        addTrayKey(title: "pgdn", label: "Page Down") { $0.send(.pageDown) }

        // Dictate / compose sheet & dismiss keyboard
        addTrayKey(symbol: "mic", label: "Message or dictate") { $0.message() }
        addTrayKey(symbol: "keyboard.chevron.compact.down", label: "Hide keyboard") { $0.resignFirstResponder() }

        trayDivider.isHidden = true
        trayDivider.translatesAutoresizingMaskIntoConstraints = false
        trayDivider.heightAnchor.constraint(equalToConstant: 0.5).isActive = true

        rootStack.addArrangedSubview(trayContainer)
        rootStack.addArrangedSubview(trayDivider)
    }

    // MARK: Button Builders & Styling

    private func makePrimaryTextButton(title: String, label: String, lines: Int = 1, fontSize: CGFloat,
                                       action: @escaping (TerminalSurface) -> Void) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.titleLabel?.font = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .medium)
        button.titleLabel?.numberOfLines = lines
        button.titleLabel?.textAlignment = .center
        button.titleLabel?.lineBreakMode = .byClipping
        button.accessibilityLabel = label
        button.layer.cornerRadius = 7
        button.addAction(UIAction { [weak self] _ in
            guard let self, let surface = self.surface else { return }
            self.tapFeedback()
            action(surface)
        }, for: .touchUpInside)
        primaryTextButtons.append(button)
        return button
    }

    private func makePrimarySymbolButton(symbol: String, label: String,
                                         action: @escaping (TerminalSurface) -> Void) -> UIButton {
        let button = UIButton(type: .system)
        let config = UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        button.setImage(UIImage(systemName: symbol, withConfiguration: config), for: .normal)
        button.accessibilityLabel = label
        button.layer.cornerRadius = 7
        button.addAction(UIAction { [weak self] _ in
            guard let self, let surface = self.surface else { return }
            self.tapFeedback()
            action(surface)
        }, for: .touchUpInside)
        primarySymbolButtons.append(button)
        return button
    }

    private func configureModifierButton(_ button: UIButton, title: String, label: String, action: @escaping () -> Void) {
        button.setTitle(title, for: .normal)
        button.titleLabel?.font = UIFont.monospacedSystemFont(ofSize: 14, weight: .medium)
        button.accessibilityLabel = label
        button.layer.cornerRadius = 7
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
    }

    private func addTrayKey(title: String? = nil, symbol: String? = nil, label: String, repeats: Bool = false,
                            action: @escaping (TerminalSurface) -> Void) {
        var config = UIButton.Configuration.filled()
        config.cornerStyle = .medium
        if let title {
            config.title = title
            config.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 10, bottom: 5, trailing: 10)
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var out = incoming
                out.font = UIFont.monospacedSystemFont(ofSize: 13.5, weight: .medium)
                return out
            }
        }
        if let symbol {
            let symConfig = UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
            config.image = UIImage(systemName: symbol, withConfiguration: symConfig)
            config.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 11, bottom: 5, trailing: 11)
        }
        let button = UIButton(configuration: config)
        button.accessibilityLabel = label
        button.heightAnchor.constraint(equalToConstant: 30).isActive = true

        let press = { [weak self] in
            guard let self, let surface = self.surface else { return }
            self.tapFeedback()
            action(surface)
        }
        if repeats {
            button.addAction(UIAction { [weak self] _ in
                press()
                self?.repeating?.invalidate()
                self?.repeating = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { _ in
                    self?.repeating = Timer.scheduledTimer(withTimeInterval: 0.055, repeats: true) { _ in press() }
                }
            }, for: .touchDown)
            for event: UIControl.Event in [.touchUpInside, .touchUpOutside, .touchCancel] {
                button.addAction(UIAction { [weak self] _ in
                    self?.repeating?.invalidate()
                    self?.repeating = nil
                }, for: event)
            }
        } else {
            button.addAction(UIAction { _ in press() }, for: .touchUpInside)
        }

        trayButtons.append(button)
        trayRow.addArrangedSubview(button)
    }

    private func handleModifierTap(isControl: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        if isControl {
            let isDouble = (now - lastControlTap) < 0.32
            lastControlTap = now
            switch surface?.controlState ?? .off {
            case .off:
                tapFeedback()
                surface?.controlState = .armed
            case .armed:
                if isDouble {
                    lockFeedback()
                    surface?.controlState = .locked
                } else {
                    tapFeedback()
                    surface?.controlState = .off
                }
            case .locked:
                tapFeedback()
                surface?.controlState = .off
            }
        } else {
            let isDouble = (now - lastAltTap) < 0.32
            lastAltTap = now
            switch surface?.altState ?? .off {
            case .off:
                tapFeedback()
                surface?.altState = .armed
            case .armed:
                if isDouble {
                    lockFeedback()
                    surface?.altState = .locked
                } else {
                    tapFeedback()
                    surface?.altState = .off
                }
            case .locked:
                tapFeedback()
                surface?.altState = .off
            }
        }
    }

    private func styleModifier(_ button: UIButton, title: String, state: ModifierLatch) {
        let label = state == .locked ? "\(title)•" : title
        button.setTitle(label, for: .normal)
        switch state {
        case .off:
            button.backgroundColor = .clear
            button.setTitleColor(theme.accessorySymbolColor, for: .normal)
            button.accessibilityTraits = .button
        case .armed:
            button.backgroundColor = theme.accessoryAccent.withAlphaComponent(0.24)
            button.setTitleColor(theme.accessoryAccent, for: .normal)
            button.accessibilityTraits = [.button, .selected]
        case .locked:
            button.backgroundColor = theme.accessoryAccent
            button.setTitleColor(theme.isDark ? UIColor(hex: 0x0e111a) : .white, for: .normal)
            button.accessibilityTraits = [.button, .selected]
        }
    }

    private func stylePasteButton() {
        var config = UIButton.Configuration.filled()
        config.title = "Paste"
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10)
        config.baseBackgroundColor = theme.accessoryKeyHighlight
        config.baseForegroundColor = theme.isDark ? UIColor(hex: 0xd9e0f2) : .label
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.systemFont(ofSize: 12.5, weight: .semibold)
            return out
        }
        pasteButton.configuration = config
    }

    private func styleTrayToggle() {
        let config = UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        trayToggleButton.setImage(
            UIImage(systemName: trayExpanded ? "square.grid.2x2.fill" : "square.grid.2x2", withConfiguration: config),
            for: .normal
        )
        trayToggleButton.layer.cornerRadius = 8
        if trayExpanded {
            trayToggleButton.backgroundColor = theme.accessoryAccent.withAlphaComponent(0.22)
            trayToggleButton.tintColor = theme.accessoryAccent
        } else {
            trayToggleButton.backgroundColor = theme.accessoryKeyHighlight
            trayToggleButton.tintColor = theme.accessorySymbolColor
        }
    }

    private func styleTrayKey(_ button: UIButton) {
        var config = button.configuration ?? .filled()
        config.baseBackgroundColor = theme.accessoryKeyHighlight
        config.baseForegroundColor = theme.isDark ? UIColor(hex: 0xd9e0f2) : .label
        button.configuration = config
    }

    private func tapFeedback() {
        UIDevice.current.playInputClick()
        lightHaptic.impactOccurred(intensity: 0.55)
    }

    private func lockFeedback() {
        UIDevice.current.playInputClick()
        mediumHaptic.impactOccurred(intensity: 0.75)
    }
}
