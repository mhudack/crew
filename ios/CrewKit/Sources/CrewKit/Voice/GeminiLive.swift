import Foundation

/// Gemini Live's wire format, as share/voice/SPEC.md describes it: what the
/// supervisor sends, and what comes back.
public enum GeminiLive {
    public static let model = "models/gemini-4-live"
    public static let textModel = "models/gemini-3.5-flash-lite"
    public static let ttsModel = "models/gemini-3.8-flash-lite-tts"
    public static let defaultVoice = "Puck"
    public static let url = URL(string:
        "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")!
    public static let textURL = URL(string:
        "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-flash-lite:streamGenerateContent?alt=sse")!
    public static let ttsURL = URL(string:
        "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.8-flash-lite-tts:streamGenerateContent?alt=sse")!
    /// The header the key goes in (never in a URL, where it could be logged).
    public static let keyHeader = "x-goog-api-key"

    /// Prebuilt voices to choose from in Settings.
    public static let voices = ["Puck", "Charon", "Kore", "Fenrir", "Aoede", "Leda", "Orus", "Zephyr"]

    /// The nine tools, given to the model verbatim: the same text as
    /// SPEC.md's "Declarations" block (a test checks).
    public static let toolDeclarationsText = #"""
[
 {"name": "list_agents", "behavior": "NON_BLOCKING", "description": "List every agent Crew can see, on every computer, with its state and any question it's waiting on, plus connected computers and their recent folders.", "parameters": {"type": "OBJECT", "properties": {}}},
 {"name": "read", "behavior": "NON_BLOCKING", "description": "Read the end of an agent's terminal screen, to see what it is doing or asking.", "parameters": {"type": "OBJECT", "properties": {"agent": {"type": "STRING", "description": "The agent, as the person said it."}, "lines": {"type": "INTEGER", "description": "How many lines from the bottom, default 40."}}, "required": ["agent"]}},
 {"name": "say", "behavior": "NON_BLOCKING", "description": "Send an instruction or message to an agent, as if typed and submitted.", "parameters": {"type": "OBJECT", "properties": {"agent": {"type": "STRING"}, "text": {"type": "STRING", "description": "What to send, in the person's words."}, "confirmed": {"type": "BOOLEAN", "description": "True only after the person said yes to your read-back of a destructive instruction."}}, "required": ["agent", "text"]}},
 {"name": "answer", "behavior": "NON_BLOCKING", "description": "Answer the question or permission prompt an agent is waiting on.", "parameters": {"type": "OBJECT", "properties": {"agent": {"type": "STRING", "description": "Omit for the agent that asked most recently."}, "request": {"type": "STRING", "description": "Exact observation.request.id returned by read or list_agents for the question the user answered."}, "choice": {"type": "STRING", "description": "An offered choice from observation.request.choices. Never infer a number."}, "confirmed": {"type": "BOOLEAN", "description": "True only after the person said yes to your read-back of a destructive action."}}, "required": ["request", "choice"]}},
 {"name": "focus", "behavior": "NON_BLOCKING", "description": "Show an agent on screen; it becomes the one 'it' refers to.", "parameters": {"type": "OBJECT", "properties": {"agent": {"type": "STRING"}}, "required": ["agent"]}},
 {"name": "close", "behavior": "NON_BLOCKING", "description": "Close an agent: stop it and take it off the list. Always read it back and wait for a yes first.", "parameters": {"type": "OBJECT", "properties": {"agent": {"type": "STRING"}, "confirmed": {"type": "BOOLEAN", "description": "True only after the person said yes to your read-back."}}, "required": ["agent"]}},
 {"name": "create", "behavior": "NON_BLOCKING", "description": "Start a new agent (claude, codex, or agy) in a folder on a computer.", "parameters": {"type": "OBJECT", "properties": {"agent": {"type": "STRING", "description": "claude (Claude Code), codex (Codex), or agy (Antigravity)."}, "folder": {"type": "STRING", "description": "Folder path on that computer (e.g. ~/Work/crew), or a project name from its recent folders; empty for home."}, "computer": {"type": "STRING", "description": "Computer name; omit to use the focused or only connected computer."}, "name": {"type": "STRING", "description": "Optional display name for the agent; defaults to the folder's name."}, "skip_permissions": {"type": "BOOLEAN", "description": "Run without permission prompts. Only set true after the person confirms your read-back."}, "confirmed": {"type": "BOOLEAN", "description": "True only after the person said yes to your read-back of starting with skip_permissions."}}, "required": ["agent"]}},
 {"name": "config", "behavior": "NON_BLOCKING", "description": "Read or update Crew configuration for desktop or ios (e.g. display.fontSize, voice.voice, voice.language, voice.bargeIn). Changes apply live and sync across devices.", "parameters": {"type": "OBJECT", "properties": {"action": {"type": "STRING", "description": "get or set."}, "target": {"type": "STRING", "description": "desktop, ios, or all (for get)."}, "key": {"type": "STRING", "description": "Dotted setting key such as display.fontSize, voice.voice, voice.language, or voice.bargeIn."}, "value": {"type": "STRING", "description": "New value when action is set (e.g. 16, Kore, da-DK, true)."}}, "required": ["action"]}},
 {"name": "notify_user", "behavior": "NON_BLOCKING", "description": "Send a push notification to the user's desktop and/or phone. Use SPARINGLY — ONLY when the user explicitly asked to be notified (for example, 'ping me when this finishes'). Never send unsolicited notifications.", "parameters": {"type": "OBJECT", "properties": {"message": {"type": "STRING", "description": "Short, self-contained notification body (1-2 sentences)."}, "title": {"type": "STRING", "description": "Optional concise title; defaults to 'Crew Supervisor'."}, "target": {"type": "STRING", "description": "Where to deliver: all (default), desktop, or phone."}}, "required": ["message"]}}
]
"""#

    public static let toolDeclarations: JSON = (try? JSON.parse(toolDeclarationsText)) ?? []

    /// Declarations formatted for standard generateContent (strips Live-only `behavior`).
    public static func textDeclarations(from declarations: JSON = toolDeclarations) -> JSON {
        .array(declarations.array.map { decl in
            guard case .object(var dict) = decl else { return decl }
            dict.removeValue(forKey: "behavior")
            return .object(dict)
        })
    }

    /// The declarations from SPEC.md's text, as the apps read them at run
    /// time from the bundled copy; nil if it has no such block.
    public static func declarations(fromSpec spec: String) -> JSON? {
        guard let start = spec.range(of: "Declarations, given to the model verbatim"),
              let open = spec.range(of: "```json\n", range: start.upperBound..<spec.endIndex),
              let close = spec.range(of: "```", range: open.upperBound..<spec.endIndex),
              let json = try? JSON.parse(String(spec[open.upperBound..<close.lowerBound])),
              !json.array.isEmpty else { return nil }
        return json
    }

    /// The first message: everything the session is set up with. `handle`
    /// resumes an earlier session.
    public static func setup(instruction: String, voice: String, vocabulary: [String], handle: String?,
                             declarations: JSON = toolDeclarations, language: String = "en-US",
                             outputTranscription: Bool = true) -> JSON {
        var resumption: [String: JSON] = [:]
        if let handle { resumption["handle"] = .string(handle) }
        var setup: [String: JSON] = [
            "model": .string(model),
            "generationConfig": [
                "responseModalities": ["AUDIO"],
                "thinkingConfig": ["thinkingLevel": "MINIMAL"],
                "speechConfig": ["languageCode": .string(language), "voiceConfig": ["prebuiltVoiceConfig": ["voiceName": .string(voice.isEmpty ? defaultVoice : voice)]]],
            ],
            "realtimeInputConfig": [
                "automaticActivityDetection": [
                    "startOfSpeechSensitivity": "START_SENSITIVITY_HIGH",
                    "endOfSpeechSensitivity": "END_SENSITIVITY_HIGH",
                    "silenceDurationMs": 350,
                ],
            ],
            "systemInstruction": ["parts": [["text": .string(instruction)]]],
            "inputAudioTranscription": ["customVocabulary": JSON(vocabulary), "languageCodes": [.string(language)]],
            "sessionResumption": .object(resumption),
            "contextWindowCompression": ["slidingWindow": [:]],
        ]
        if !declarations.array.isEmpty {
            setup["tools"] = [["functionDeclarations": declarations]]
        }
        if outputTranscription {
            setup["outputAudioTranscription"] = [:]
        }
        return ["setup": .object(setup)]
    }

    /// Stateless TTS request body: reads `text` verbatim using `voice` (24 kHz mono PCM).
    public static func ttsBody(text: String, voice: String) -> JSON {
        [
            "contents": [["role": "user", "parts": [["text": .string(text)]]]],
            "generationConfig": [
                "responseModalities": ["AUDIO"],
                "speechConfig": [
                    "voiceConfig": [
                        "prebuiltVoiceConfig": ["voiceName": .string(voice.isEmpty ? defaultVoice : voice)],
                    ],
                ],
            ],
        ]
    }

    /// Extracts 24 kHz mono s16le PCM bytes from a Gemini TTS `inlineData` part
    /// (supports raw `audio/pcm`, `audio/L16`, and RIFF/WAVE-wrapped `audio/wav`).
    public static func extractPCM(mimeType: String, data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        let low = mimeType.lowercased()
        if low.hasPrefix("audio/pcm") || low.hasPrefix("audio/l16") {
            return data
        }
        let isWav = low.hasPrefix("audio/wav")
            || (data.count >= 12 && data.starts(with: Data("RIFF".utf8)) && data.subdata(in: 8..<12) == Data("WAVE".utf8))
        if isWav {
            let marker = Data("data".utf8)
            if let range = data.range(of: marker, in: 12..<data.count), range.upperBound + 4 <= data.count {
                return data.subdata(in: (range.upperBound + 4)..<data.count)
            }
            return data.count > 44 ? data.subdata(in: 44..<data.count) : nil
        }
        return nil
    }

    /// The device's language as BCP-47 ("en-US"), and its name in English,
    /// for telling the model outright: left to guess from a quiet
    /// microphone, it has answered in Korean.
    public static func language(_ locale: Locale = .current) -> (code: String, name: String) {
        guard let language = locale.language.languageCode?.identifier,
              let region = locale.region?.identifier else { return ("en-US", "English") }
        return Self.language(code: "\(language)-\(region)")
    }

    /// A chosen language, such as "da-DK", with its name in English.
    public static func language(code: String) -> (code: String, name: String) {
        let language = String(code.prefix { $0 != "-" })
        return (code, Locale(identifier: "en").localizedString(forLanguageCode: language) ?? "English")
    }

    /// The languages to choose from, as the desktop offers them: the ones
    /// Gemini Live speaks, and Danish.
    public static let languages = [
        "ar-EG", "bn-IN", "da-DK", "de-DE", "en-AU", "en-GB", "en-IN", "en-US", "es-ES", "es-US",
        "fi-FI", "fr-CA", "fr-FR", "gu-IN", "hi-IN", "id-ID", "it-IT", "ja-JP", "kn-IN", "ko-KR",
        "ml-IN", "mr-IN", "nb-NO", "nl-NL", "pl-PL", "pt-BR", "ru-RU", "sv-SE", "ta-IN", "te-IN",
        "th-TH", "tr-TR", "uk-UA", "vi-VN", "zh-CN",
    ]

    /// 16 kHz mono s16le PCM from the microphone.
    public static func audio(_ pcm: Data) -> JSON {
        ["realtimeInput": ["audio": ["mimeType": "audio/pcm;rate=16000", "data": .string(pcm.base64EncodedString())]]]
    }

    /// The microphone stopped (muted, or paused).
    public static let audioStreamEnd: JSON = ["realtimeInput": ["audioStreamEnd": true]]

    /// Text from Crew as a turn of its own, such as an announcement.
    public static func text(_ text: String) -> JSON {
        ["clientContent": ["turns": [["role": "user", "parts": [["text": .string(text)]]]], "turnComplete": true]]
    }

    /// Background context from Crew (e.g. a silent terminal screen update)
    /// added to the session without triggering a reply.
    public static func context(_ text: String) -> JSON {
        ["clientContent": ["turns": [["role": "user", "parts": [["text": .string(text)]]]], "turnComplete": false]]
    }

    public static func toolResponse(id: String, name: String, response: JSON, scheduling: String? = "WHEN_IDLE") -> JSON {
        var entry: [String: JSON] = [
            "id": .string(id), "name": .string(name), "response": response,
        ]
        if let scheduling { entry["scheduling"] = .string(scheduling) }
        return ["toolResponse": ["functionResponses": [.object(entry)]]]
    }

    public struct FunctionCall: Equatable, Sendable {
        public var id: String
        public var name: String
        public var args: JSON

        public init(id: String, name: String, args: JSON) {
            self.id = id
            self.name = name
            self.args = args
        }
    }

    /// One thing a server message says. A message can say several.
    public enum Event: Equatable, Sendable {
        case setupComplete
        /// 24 kHz mono s16le PCM to play.
        case audio(Data)
        case outputTranscription(String)
        case inputTranscription(String)
        case voiceActivityStart
        case voiceActivityEnd
        case interrupted
        case generationComplete
        case turnComplete
        case toolCall([FunctionCall])
        case toolCallCancellation([String])
        case resumptionHandle(String)
        case goAway
        /// The server reports an error in a message rather than a close.
        case error(String)
    }

    /// What a server message (text or binary, both JSON) says. Empty
    /// messages, and ones this doesn't know, say nothing.
    public static func events(_ data: Data) throws -> [Event] {
        try events(JSON.parse(data))
    }

    public static func events(_ message: JSON) -> [Event] {
        var events: [Event] = []
        if message.contains("setupComplete") { events.append(.setupComplete) }
        if let vaType = message["voiceActivity"]["type"].string {
            if vaType == "ACTIVITY_START" { events.append(.voiceActivityStart) }
            else if vaType == "ACTIVITY_END" { events.append(.voiceActivityEnd) }
        }
        let content = message["serverContent"]
        for part in content["modelTurn"]["parts"].array {
            let inline = part["inlineData"]
            if let mime = inline["mimeType"].string, mime.hasPrefix("audio/pcm"),
               let base64 = inline["data"].string, let pcm = Data(base64Encoded: base64), !pcm.isEmpty {
                events.append(.audio(pcm))
            }
        }
        if let text = content["inputTranscription"]["text"].string, !text.isEmpty {
            events.append(.inputTranscription(text))
        }
        if let text = content["outputTranscription"]["text"].string, !text.isEmpty {
            events.append(.outputTranscription(text))
        }
        if content["interrupted"].bool == true { events.append(.interrupted) }
        if content["generationComplete"].bool == true { events.append(.generationComplete) }
        if content["turnComplete"].bool == true { events.append(.turnComplete) }
        let calls = message["toolCall"]["functionCalls"].array.compactMap { call -> FunctionCall? in
            guard let name = call["name"].string else { return nil }
            return FunctionCall(id: call["id"].string ?? "", name: name, args: call["args"].isNull ? [:] : call["args"])
        }
        if !calls.isEmpty { events.append(.toolCall(calls)) }
        let cancelled = message["toolCallCancellation"]["ids"].array.compactMap(\.string)
        if !cancelled.isEmpty { events.append(.toolCallCancellation(cancelled)) }
        let update = message["sessionResumptionUpdate"]
        if update["resumable"].bool == true, let handle = update["newHandle"].string, !handle.isEmpty {
            events.append(.resumptionHandle(handle))
        }
        if message.contains("goAway") { events.append(.goAway) }
        if let error = message["error"]["message"].string { events.append(.error(error)) }
        return events
    }
}
