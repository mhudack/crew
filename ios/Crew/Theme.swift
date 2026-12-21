import CrewKit
import SwiftUI
import UIKit

/// Terminal font choices on iOS. Defaults to bundled JetBrains Mono for crisp
/// legibility on mobile screens, with SF Mono and Menlo as system options.
enum TerminalFontChoice: String, CaseIterable, Identifiable {
    case jetBrainsMono = "jetbrains"
    case sfMono = "sfmono"
    case menlo = "menlo"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .jetBrainsMono: return "JetBrains Mono"
        case .sfMono: return "SF Mono"
        case .menlo: return "Menlo"
        }
    }
}

/// Terminal color theme choices on iOS. Defaults to Auto (Midnight in dark mode,
/// Latte in light mode); Midnight can also be pinned regardless of system mode.
enum TerminalThemeChoice: String, CaseIterable, Identifiable {
    case auto = "auto"
    case midnight = "midnight"
    case mocha = "mocha"
    case latte = "latte"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "Automatic"
        case .midnight: return "Midnight"
        case .mocha: return "Catppuccin Mocha"
        case .latte: return "Catppuccin Latte"
        }
    }
}

/// The terminal's colors. Midnight is the default dark palette (deep navy-slate
/// with crisp high-contrast accents), alongside Catppuccin Mocha and Latte.
struct TerminalTheme: Equatable {
    var foreground: UIColor
    var background: UIColor
    var cursor: UIColor
    var isDark: Bool
    /// ANSI 0–15.
    var palette: [UIColor]

    /// Deep midnight navy-charcoal palette tuned for high contrast on OLED screens.
    static let midnight = TerminalTheme(
        foreground: UIColor(hex: 0xe2e6f3), background: UIColor(hex: 0x121420), cursor: UIColor(hex: 0x45c486),
        isDark: true,
        palette: [0x262a3e, 0xf7768e, 0x50d18a, 0xe5b567, 0x6aa6ff, 0xc792ea, 0x56d4dd, 0xcdd5eb,
                  0x646d8a, 0xff8ca3, 0x73e6a8, 0xf2c97d, 0x89bcff, 0xd8a8f8, 0x7ce6ee, 0xf4f7ff].map(UIColor.init(hex:)))

    static let latte = TerminalTheme(
        foreground: UIColor(hex: 0x4c4f69), background: UIColor(hex: 0xeff1f5), cursor: UIColor(hex: 0xdc8a78),
        isDark: false,
        palette: [0x5c5f77, 0xd20f39, 0x40a02b, 0xdf8e1d, 0x1e66f5, 0xea76cb, 0x179299, 0xacb0be,
                  0x6c6f85, 0xd20f39, 0x40a02b, 0xdf8e1d, 0x1e66f5, 0xea76cb, 0x179299, 0xbcc0cc].map(UIColor.init(hex:)))

    static let mocha = TerminalTheme(
        foreground: UIColor(hex: 0xcdd6f4), background: UIColor(hex: 0x1e1e2e), cursor: UIColor(hex: 0xf5e0dc),
        isDark: true,
        palette: [0x45475a, 0xf38ba8, 0xa6e3a1, 0xf9e2af, 0x89b4fa, 0xf5c2e7, 0x94e2d5, 0xbac2de,
                  0x585b70, 0xf38ba8, 0xa6e3a1, 0xf9e2af, 0x89b4fa, 0xf5c2e7, 0x94e2d5, 0xa6adc8].map(UIColor.init(hex:)))

    static func of(_ scheme: ColorScheme, choice: TerminalThemeChoice = .auto) -> TerminalTheme {
        switch choice {
        case .auto: return scheme == .dark ? midnight : latte
        case .midnight: return midnight
        case .mocha: return mocha
        case .latte: return latte
        }
    }

    var accessoryBackground: UIColor {
        isDark ? UIColor(hex: 0x171926) : UIColor.secondarySystemBackground
    }

    var accessoryKeyHighlight: UIColor {
        isDark ? UIColor(hex: 0x2a2f45) : UIColor(white: 0.86, alpha: 1)
    }

    var accessoryForeground: UIColor {
        isDark ? UIColor(hex: 0x8ec07c) : UIColor.label
    }

    var accessorySymbolColor: UIColor {
        isDark ? UIColor(hex: 0x67d6a5) : UIColor.label
    }

    var accessoryAccent: UIColor {
        isDark ? UIColor(hex: 0x50d18a) : UIColor(hex: 0x1e66f5)
    }

    func color(_ color: TermColor) -> UIColor {
        switch color {
        case .defaultForeground: return foreground
        case .defaultBackground: return background
        case .indexed(let index) where index < 16: return palette[Int(index)]
        case .indexed(let index):
            let (r, g, b) = TermColor.xterm(index)
            return UIColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
        case .rgb(let r, let g, let b):
            return UIColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
        }
    }
}

extension UIColor {
    convenience init(hex: Int) {
        self.init(red: CGFloat(hex >> 16 & 0xff) / 255, green: CGFloat(hex >> 8 & 0xff) / 255,
                  blue: CGFloat(hex & 0xff) / 255, alpha: 1)
    }
}

extension Color {
    init(hex: Int) {
        self.init(red: Double(hex >> 16 & 0xff) / 255, green: Double(hex >> 8 & 0xff) / 255, blue: Double(hex & 0xff) / 255)
    }

    /// Crew's accent: Cosmos Latte's blue.
    static let crewAccent = Color(hex: 0x1e66f5)
}

/// The status dot, as the window's sidebar draws it.
struct StatusDot: View {
    var status: Agent.Status
    @State private var pulse = false

    var body: some View {
        ZStack {
            switch status {
            case .notStarted, .stopped:
                Circle().strokeBorder(Color.secondary, lineWidth: 1.5)
            case .running:
                Circle().fill(Color.green)
            case .busy:
                Circle().fill(Color.crewAccent)
                    .opacity(pulse ? 0.35 : 1)
                    .animation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: pulse)
                    .onAppear { pulse = true }
            case .attention:
                Circle().fill(Color.crewAccent)
            case .failed:
                Circle().fill(Color.red)
            }
        }
        .frame(width: 10, height: 10)
        .accessibilityLabel(label)
    }

    private var label: String {
        switch status {
        case .notStarted: return "Not started"
        case .running: return "Running"
        case .busy: return "Working"
        case .attention: return "Waiting for you"
        case .stopped: return "Stopped"
        case .failed: return "Stopped with a problem"
        }
    }
}

/// Terminal font and color theme pickers for Settings.
struct TerminalDisplayPickers: View {
    @AppStorage("terminalFontChoice") private var fontChoiceRaw = TerminalFontChoice.jetBrainsMono.rawValue
    @AppStorage("terminalThemeChoice") private var themeChoiceRaw = TerminalThemeChoice.auto.rawValue

    var body: some View {
        Picker("Terminal font", selection: $fontChoiceRaw) {
            ForEach(TerminalFontChoice.allCases) { choice in
                Text(choice.label).tag(choice.rawValue)
            }
        }
        Picker("Terminal theme", selection: $themeChoiceRaw) {
            ForEach(TerminalThemeChoice.allCases) { choice in
                Text(choice.label).tag(choice.rawValue)
            }
        }
    }
}
