import Foundation

/// Voices and spoken recognition languages offered in Crew Settings (matching desktop).
public enum VoiceCatalog {
    public static let defaultVoice = "Puck"

    /// Built-in voices mapped to Kokoro-82M v1.0 speakers.
    public static let voices = ["Puck", "Charon", "Kore", "Fenrir", "Aoede", "Leda", "Orus", "Zephyr"]

    /// Supported BCP-47 speech recognition languages.
    public static let languages = [
        "ar-EG", "bn-IN", "da-DK", "de-DE", "en-AU", "en-GB", "en-IN", "en-US", "es-ES", "es-US",
        "fi-FI", "fr-CA", "fr-FR", "gu-IN", "hi-IN", "id-ID", "it-IT", "ja-JP", "kn-IN", "ko-KR",
        "ml-IN", "mr-IN", "nb-NO", "nl-NL", "pl-PL", "pt-BR", "ru-RU", "sv-SE", "ta-IN", "te-IN",
        "th-TH", "tr-TR", "uk-UA", "vi-VN", "zh-CN",
    ]

    /// The device's language as BCP-47 ("en-US"), with its English name.
    public static func language(_ locale: Locale = .current) -> (code: String, name: String) {
        guard let language = locale.language.languageCode?.identifier,
              let region = locale.region?.identifier else { return ("en-US", "English") }
        return Self.language(code: "\(language)-\(region)")
    }

    /// A chosen BCP-47 language, such as "da-DK", with its English name.
    public static func language(code: String) -> (code: String, name: String) {
        let language = String(code.prefix { $0 != "-" })
        return (code, Locale(identifier: "en").localizedString(forLanguageCode: language) ?? "English")
    }
}
