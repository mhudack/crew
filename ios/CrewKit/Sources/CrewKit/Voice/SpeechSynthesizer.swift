import Foundation

/// On-device text-to-speech engine abstraction for CrewKit.
/// Implemented on iOS by `KokoroSynthesizer` (Kokoro-82M INT8 via sherpa-onnx),
/// and stubbed in unit tests without linking ONNX Runtime.
public protocol SpeechSynthesizer: AnyObject {
    func synthesize(
        text: String,
        voice: String,
        speed: Float,
        onChunk: @escaping (Data) -> Void,
        onStatus: @escaping (String) -> Void,
        onComplete: @escaping (Result<Void, Error>) -> Void
    )
    func cancel()
}

/// Kokoro-82M v1.0 INT8 voice mapping, model manifest, text normalization, and
/// PCM conversion helpers shared by iOS and tested in CrewKit.
public enum KokoroModels {
    public static let defaultBaseURL =
        "https://huggingface.co/csukuangfj/kokoro-int8-multi-lang-v1_0/resolve/main/"
    public static let tokensFileName = "tokens.txt"
    public static let lexiconFileName = "lexicon-us-en.txt"
    public static let voicesFileName = "voices.bin"
    public static let modelFileName = "model.int8.onnx"
    public static let requiredFiles = [
        tokensFileName,
        lexiconFileName,
        voicesFileName,
        modelFileName,
    ]

    private static let speakerMap: [String: Int32] = [
        // Crew's built-in voice names mapped to matching Kokoro v1.0 voices
        "puck": 18,       // am_puck
        "kore": 5,        // af_kore
        "aoede": 1,       // af_aoede
        "fenrir": 14,     // am_fenrir
        "charon": 17,     // am_onyx
        "leda": 3,        // af_heart
        "orus": 11,       // am_adam
        "zephyr": 10,     // af_sky
        // Direct Kokoro v1.0 speaker names
        "af_alloy": 0,
        "af_aoede": 1,
        "af_bella": 2,
        "af_heart": 3,
        "af_jessica": 4,
        "af_kore": 5,
        "af_nicole": 6,
        "af_nova": 7,
        "af_river": 8,
        "af_sarah": 9,
        "af_sky": 10,
        "am_adam": 11,
        "am_echo": 12,
        "am_eric": 13,
        "am_fenrir": 14,
        "am_liam": 15,
        "am_michael": 16,
        "am_onyx": 17,
        "am_puck": 18,
        "am_santa": 19,
        "bf_alice": 20,
        "bf_emma": 21,
        "bf_isabella": 22,
        "bf_lily": 23,
        "bm_daniel": 24,
        "bm_fable": 25,
        "bm_george": 26,
        "bm_lewis": 27,
    ]

    public static func speakerId(for voiceName: String) -> Int32 {
        let key = voiceName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return speakerMap[key] ?? 18 // am_puck
    }

    /// Converts mono Float32 samples in `[-1, 1]` to 16-bit signed little-endian PCM.
    public static func floatToPcm16(_ samples: UnsafeBufferPointer<Float>) -> Data {
        guard !samples.isEmpty else { return Data() }
        var data = Data(count: samples.count * 2)
        data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            for i in 0..<samples.count {
                let clamped = max(-1.0 as Float, min(1.0 as Float, samples[i]))
                let val = Int16((clamped * 32767.0).rounded()).littleEndian
                withUnsafeBytes(of: val) { bytes in
                    raw[i * 2] = bytes[0]
                    raw[i * 2 + 1] = bytes[1]
                }
            }
        }
        return data
    }

    /// Cleans markdown, splits camelCase/snake_case, expands numbers and common
    /// developer/Crew terms so `lexicon-us-en.txt` pronounces replies cleanly.
    public static func normalizeText(_ raw: String) -> String {
        var s = raw
        s = replaceRegex(s, pattern: "```[\\s\\S]*?```", template: " code block in chat ")
        s = replaceRegex(s, pattern: "\\[([^\\]]+)\\]\\([^)]+\\)", template: "$1")

        s = s.replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "*", with: "")
            .replacingOccurrences(of: "\u{2014}", with: ", ")
            .replacingOccurrences(of: "\u{2013}", with: ", ")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{201C}", with: "")
            .replacingOccurrences(of: "\u{201D}", with: "")
            .replacingOccurrences(of: "\u{2026}", with: ".")

        s = replaceRegex(s, pattern: "(^|\\n)\\s*#{1,6}\\s+", template: "$1")
        s = replaceRegex(s, pattern: "(^|\\n)\\s*[-•]\\s+", template: "$1")

        s = replaceRegex(s, pattern: "(\\d+(?:\\.\\d+)?)%", template: "$1 percent")
        s = replaceRegex(s, pattern: "\\$(\\d+(?:\\.\\d+)?)", template: "$1 dollars")
        s = replaceRegex(s, pattern: "#(\\d+)", template: "number $1")
        s = replaceRegex(s, pattern: "\\bv(\\d+(?:\\.\\d+)+)\\b", template: "version $1")

        s = s.replacingOccurrences(of: "&", with: " and ")
            .replacingOccurrences(of: "+", with: " plus ")
            .replacingOccurrences(of: "=", with: " equals ")
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "/", with: " ")
            .replacingOccurrences(of: "\\", with: " ")
            .replacingOccurrences(of: "\n", with: ". ")

        let terms: [(String, String)] = [
            ("crewd", "crew d"),
            ("fulldna", "full d n a"),
            ("testflight", "test flight"),
            ("github", "git hub"),
            ("tinyasr", "tiny a s r"),
            ("macos", "mac o s"),
            ("ios", "eye o s"),
            ("json", "jay son"),
            ("sql", "sequel"),
            ("oauth", "o auth"),
            ("apns", "a p n s"),
            ("onnx", "on nix"),
            ("cmake", "c make"),
            ("xcode", "x code"),
            ("swiftui", "swift u i"),
            ("cpp", "c plus plus"),
        ]
        for (term, spoken) in terms {
            s = replaceRegex(s, pattern: "\\b\(term)\\b", template: spoken, options: [.caseInsensitive])
        }

        // Split camelCase and letter-digit boundaries.
        s = replaceRegex(s, pattern: "([a-z])([A-Z])", template: "$1 $2")
        s = replaceRegex(s, pattern: "([A-Z]+)([A-Z][a-z])", template: "$1 $2")
        s = replaceRegex(s, pattern: "([A-Za-z])(\\d)", template: "$1 $2")
        s = replaceRegex(s, pattern: "(\\d)([A-Za-z])", template: "$1 $2")

        // Expand numbers (integers and decimals) into English words.
        s = replaceMatches(s, pattern: "\\b\\d+(?:\\.\\d+)?\\b") { token in
            expandNumericToken(token)
        }

        // Spell out short ALL-CAPS acronyms (2–4 letters) that aren't normal words.
        let keepCaps: Set<String> = [
            "OK", "NO", "US", "AM", "PM", "GO", "TO", "IN", "ON", "OF", "OR", "IF",
            "IS", "IT", "AS", "AT", "BY", "DO", "UP", "SO", "ALL", "AND", "THE", "FOR",
            "NOT", "YES", "RAM", "APP", "MAC", "RUN", "FIX", "NEW", "SET", "GET", "ADD",
            "END", "MAX", "MIN", "LOG", "DEV", "DONE", "PASS", "FAIL", "INFO", "WARN",
            "TEST", "SYNC", "CHAT",
        ]
        s = replaceMatches(s, pattern: "\\b[A-Z]{2,4}\\b") { word in
            if keepCaps.contains(word) { return word.lowercased() }
            return word.lowercased().map(String.init).joined(separator: " ")
        }

        s = replaceRegex(s, pattern: "\\s+", template: " ")
        s = replaceRegex(s, pattern: "\\.\\s*\\.", template: ".")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replaceRegex(
        _ input: String,
        pattern: String,
        template: String,
        options: NSRegularExpression.Options = []
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return input }
        let range = NSRange(input.startIndex..., in: input)
        return regex.stringByReplacingMatches(in: input, options: [], range: range, withTemplate: template)
    }

    private static func replaceMatches(
        _ input: String,
        pattern: String,
        transform: (String) -> String
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return input }
        let ns = input as NSString
        let matches = regex.matches(in: input, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return input }
        var out = ""
        var cursor = 0
        for m in matches {
            if m.range.location > cursor {
                out += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            }
            out += transform(ns.substring(with: m.range))
            cursor = m.range.location + m.range.length
        }
        if cursor < ns.length {
            out += ns.substring(from: cursor)
        }
        return out
    }

    private static func expandNumericToken(_ token: String) -> String {
        if let dot = token.firstIndex(of: ".") {
            let wholePart = String(token[..<dot])
            let fracPart = String(token[token.index(after: dot)...])
            if let whole = Int64(wholePart), !fracPart.isEmpty, fracPart.allSatisfy(\.isNumber) {
                let fracWords = fracPart.compactMap { ch -> String? in
                    guard let d = ch.wholeNumberValue else { return nil }
                    return integerToWords(Int64(d))
                }
                return "\(integerToWords(whole)) point \(fracWords.joined(separator: " "))"
            }
        }
        if let val = Int64(token) {
            return integerToWords(val)
        }
        return token
    }

    private static func numberUnder1000(_ n: Int) -> String {
        let ones = [
            "", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
            "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen",
            "seventeen", "eighteen", "nineteen",
        ]
        let tens = [
            "", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety",
        ]
        var parts: [String] = []
        var rem = n
        if rem >= 100 {
            parts.append(ones[rem / 100])
            parts.append("hundred")
            rem %= 100
        }
        if rem >= 20 {
            parts.append(tens[rem / 10])
            rem %= 10
        }
        if rem > 0 {
            parts.append(ones[rem])
        }
        return parts.joined(separator: " ")
    }

    private static func integerToWords(_ n: Int64) -> String {
        if n == 0 { return "zero" }
        if n < 0 { return "minus \(integerToWords(-n))" }
        if n >= 1_000_000_000 {
            return String(n).compactMap { ch -> String? in
                guard let d = ch.wholeNumberValue else { return nil }
                return integerToWords(Int64(d))
            }.joined(separator: " ")
        }
        var parts: [String] = []
        var rem = n
        if rem >= 1_000_000 {
            parts.append(numberUnder1000(Int(rem / 1_000_000)))
            parts.append("million")
            rem %= 1_000_000
        }
        if rem >= 1_000 {
            parts.append(numberUnder1000(Int(rem / 1_000)))
            parts.append("thousand")
            rem %= 1_000
        }
        if rem > 0 {
            parts.append(numberUnder1000(Int(rem)))
        }
        return parts.joined(separator: " ")
    }
}
