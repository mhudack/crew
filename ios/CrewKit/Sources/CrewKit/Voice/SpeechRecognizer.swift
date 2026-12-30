import Foundation

/// On-device streaming speech-to-text interface used by `VoiceSession` in
/// bridged mode (replacing the Gemini Live WebSocket STT path).
public protocol SpeechRecognizer: AnyObject {
    func start(
        language: String,
        contextTitle: String,
        contextDescription: String,
        onReady: @escaping () -> Void,
        onPartial: @escaping (String) -> Void,
        onCommit: @escaping (String) -> Void,
        onEndOfUtterance: @escaping (Double) -> Void,
        onStatus: @escaping (String) -> Void,
        onError: @escaping (String) -> Void
    )
    func updateContext(title: String, description: String)
    func pushAudio(_ pcm16: Data)
    func flush()
    func stop()
}

/// Shared TinyASR model-pack metadata and JSON event word-joining helpers.
public enum TinyAsrModels {
    public struct Pack: Equatable, Sendable {
        public let fileName: String
        public let langCode: String

        public init(fileName: String, langCode: String) {
            self.fileName = fileName
            self.langCode = langCode
        }
    }

    public static let defaultBaseURL = "https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models/"
    public static let vadGzFileName = "silero_vad.onnx.gz"
    public static let vadFileName = "silero_vad.onnx"

    /// Maps a BCP-47 locale (e.g. `"en-US"`, `"da-DK"`, `"fr-FR"`) to the
    /// corresponding Hugging Face INT4 `.tzf.gz` pack and TinyASR language code.
    public static func pack(for bcp47: String) -> Pack {
        let normalized = bcp47.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        let lang = normalized.split(separator: "-").first.map(String.init) ?? ""

        switch lang {
        case "en", "es", "it", "pt":
            return Pack(fileName: "en-es-it-pt.tzf.gz", langCode: lang)
        case "fr", "de":
            return Pack(fileName: "fr-de.tzf.gz", langCode: lang)
        case "nl", "sv", "da", "is", "af":
            return Pack(fileName: "nl-sv-no-da-is-af.tzf.gz", langCode: lang)
        case "nb", "no":
            return Pack(fileName: "nl-sv-no-da-is-af.tzf.gz", langCode: "nb")
        case "nn":
            return Pack(fileName: "nl-sv-no-da-is-af.tzf.gz", langCode: "nn")
        case "pl", "cs", "sk":
            return Pack(fileName: "pl-cs-sk.tzf.gz", langCode: lang)
        case "ru", "uk":
            return Pack(fileName: "en-ru-uk.tzf.gz", langCode: lang)
        case "tr", "az":
            return Pack(fileName: "tr-az.tzf.gz", langCode: lang)
        case "hu", "fi", "et":
            return Pack(fileName: "hu-fi-et.tzf.gz", langCode: lang)
        case "ro", "sq":
            return Pack(fileName: "ro-sq.tzf.gz", langCode: lang)
        case "bg", "sr", "hr", "bs", "sl", "mk":
            return Pack(fileName: "bg-sr-hr-bs-sl-mk.tzf.gz", langCode: lang)
        case "id", "ms":
            return Pack(fileName: "id-ms.tzf.gz", langCode: lang)
        case "hi", "mr", "ur":
            return Pack(fileName: "hi-mr-ur.tzf.gz", langCode: lang)
        case "ja":
            return Pack(fileName: "ja.tzf.gz", langCode: "ja")
        case "ko":
            return Pack(fileName: "ko.tzf.gz", langCode: "ko")
        case "zh":
            return Pack(fileName: "zh.tzf.gz", langCode: "zh")
        case "yue":
            return Pack(fileName: "yue.tzf.gz", langCode: "yue")
        case "ar":
            return Pack(fileName: "ar.tzf.gz", langCode: "ar")
        case "he":
            return Pack(fileName: "he.tzf.gz", langCode: "he")
        case "el":
            return Pack(fileName: "el.tzf.gz", langCode: "el")
        case "vi":
            return Pack(fileName: "vi.tzf.gz", langCode: "vi")
        case "fa":
            return Pack(fileName: "fa.tzf.gz", langCode: "fa")
        case "th", "lo":
            return Pack(fileName: "th-lo.tzf.gz", langCode: lang)
        case "lt", "lv":
            return Pack(fileName: "lt-lv.tzf.gz", langCode: lang)
        case "ka", "hy":
            return Pack(fileName: "ka-hy.tzf.gz", langCode: lang)
        case "kk", "ky":
            return Pack(fileName: "kk-ky.tzf.gz", langCode: lang)
        case "ta", "te", "kn", "ml":
            return Pack(fileName: "ta-te-kn-ml.tzf.gz", langCode: lang)
        case "bn":
            return Pack(fileName: "bn.tzf.gz", langCode: "bn")
        case "be":
            return Pack(fileName: "be.tzf.gz", langCode: "be")
        case "uz":
            return Pack(fileName: "uz.tzf.gz", langCode: "uz")
        case "am":
            return Pack(fileName: "am.tzf.gz", langCode: "am")
        case "mn":
            return Pack(fileName: "mn.tzf.gz", langCode: "mn")
        case "my":
            return Pack(fileName: "my.tzf.gz", langCode: "my")
        case "tg":
            return Pack(fileName: "tg.tzf.gz", langCode: "tg")
        case "tk":
            return Pack(fileName: "tk.tzf.gz", langCode: "tk")
        default:
            return Pack(fileName: "en-es-it-pt.tzf.gz", langCode: "en")
        }
    }

    public static func unpackedFileName(for gzFileName: String) -> String {
        gzFileName.hasSuffix(".gz") ? String(gzFileName.dropLast(3)) : gzFileName
    }

    /// Joins TinyASR JSON word entries (`{"text": ..., "join": true?}`) into text.
    public static func joinWords(_ words: [JSON]) -> String {
        var out = ""
        for item in words {
            guard let text = item["text"].string, !text.isEmpty else { continue }
            let join = item["join"].bool == true
            if !out.isEmpty && !join && !out.hasSuffix("\n") {
                out.append(" ")
            }
            out.append(text)
        }
        return out
    }
}
