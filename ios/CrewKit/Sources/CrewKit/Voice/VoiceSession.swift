import Foundation

/// A WebSocket to Gemini Live. The app's is URLSession's; tests use a fake.
/// Callbacks may come on any thread; after `onClose`, nothing more.
public protocol VoiceSocket: AnyObject {
    /// `onMessage` gets each message's bytes, from text and binary frames
    /// alike. `onClose` gets the close code and reason, when there are any.
    func open(onMessage: @escaping (Data) -> Void, onClose: @escaping (_ code: Int?, _ reason: String?) -> Void)
    func send(_ text: String)
    func close()
}

/// A fast streaming text client (Gemini `streamGenerateContent?alt=sse`) used
/// for typed Supervisor turns when voice is off. Returns a cancel closure.
public protocol VoiceTextClient: AnyObject {
    func stream(apiKey: String, body: JSON,
                onEvent: @escaping (JSON) -> Void,
                onComplete: @escaping (Result<Void, Error>) -> Void) -> () -> Void
    func warmUp()
}

public extension VoiceTextClient {
    func warmUp() {}
}

/// What the mic button shows.
public enum VoiceState: Equatable, Sendable {
    case off
    case connecting
    case listening
    /// The supervisor's voice is playing.
    case speaking
    /// A tool is running, or a reply is on its way.
    case thinking
    case error(String)
}

/// A line of the transcript.
public struct VoiceLine: Identifiable, Equatable, Sendable {
    public enum Role: Sendable {
        /// What the person said.
        case you
        /// What the supervisor said.
        case supervisor
        /// What a tool did.
        case action
        /// What Crew said: announcements, connection news.
        case notice
    }

    public let id: Int
    public var role: Role
    public var text: String
    /// More may be added (transcription comes in pieces).
    var open: Bool
    /// When it was said, in milliseconds since 1970.
    public var at: Double = (Date().timeIntervalSince1970 * 1000).rounded()
    /// Its key in the Supervisor's stream, once it's there.
    public var key: String?
    /// Remote paths of any images attached to this message.
    public var images: [String] = []

    /// Its kind in the stream, the same as the window's (src/voice.cpp).
    public var kind: String {
        switch role {
        case .you: return "you"
        case .supervisor: return "crew"
        case .action: return "action"
        case .notice: return "note"
        }
    }

    static func role(_ kind: String) -> Role? {
        switch kind {
        case "you": return .you
        case "crew": return .supervisor
        case "action": return .action
        case "note": return .notice
        default: return nil
        }
    }
}

/// The spoken conversation with Gemini Live: setup, audio both ways, tools,
/// announcements, and staying connected (resumption, goAway, backoff). Use
/// it on one queue (the main one in the app); its callbacks come there.
public final class VoiceSession {
    public struct Configuration: Equatable, Sendable {
        public var apiKey: String
        public var voice: String
        /// share/voice/prompt.md.
        public var prompt: String
        /// The tools, from SPEC.md; nil for the copy built in.
        public var declarations: JSON?
        /// BCP-47, such as "en-GB"; nil follows the device's.
        public var language: String?

        public init(apiKey: String, voice: String, prompt: String, declarations: JSON? = nil, language: String? = nil) {
            self.apiKey = apiKey
            self.voice = voice
            self.prompt = prompt
            self.declarations = declarations
            self.language = language
        }
    }

    public let tools: VoiceTools
    public private(set) var state: VoiceState = .off
    public private(set) var transcript: [VoiceLine] = []
    public private(set) var muted = false
    /// Audio is held: a phone call, or Siri.
    public private(set) var paused = false
    /// Microphone and speaker are active. When false, typed replies are read
    /// in the transcript without playing audio.
    public private(set) var voiceOn = true

    public var onState: ((VoiceState) -> Void)?
    public var onTranscript: (() -> Void)?
    /// A line of the conversation is finished: for the Supervisor's stream.
    /// Crew's own notices stay here.
    public var onLine: ((VoiceLine) -> Void)?
    /// Thin voice bridge: when set (and `useSupervisorBridge` returns true),
    /// Gemini Live acts as pure STT and forwards spoken requests into the shared
    /// stream; stateless TTS speaks the Supervisor's reply.
    public var onAskSupervisor: ((_ message: String, _ reply: @escaping (String) -> Void) -> Void)?
    /// Streaming variant: invoked with progressive `status == "streaming"` text
    /// (`isFinal == false`) and once with the final reply (`isFinal == true`) so
    /// stateless TTS can pipeline sentence-by-sentence while text is still streaming.
    public var onAskSupervisorStreaming: ((_ message: String, _ update: @escaping (_ text: String, _ isFinal: Bool) -> Void) -> Void)?
    public var useSupervisorBridge: (() -> Bool)?

    private var supervisorBridgeActive: Bool {
        (onAskSupervisorStreaming != nil || onAskSupervisor != nil) && (useSupervisorBridge?() ?? true)
    }
    private var useLocalStt: Bool {
        supervisorBridgeActive && makeSpeechRecognizer != nil
    }
    /// 24 kHz mono s16le PCM to play, in order.
    public var onAudio: ((Data) -> Void)?
    /// The person talked over the supervisor: stop playing, and drop what's
    /// queued.
    public var onInterrupted: (() -> Void)?

    private let makeSocket: (_ apiKey: String) -> VoiceSocket
    private let makeSpeechRecognizer: (() -> SpeechRecognizer)?
    private let makeSpeechSynthesizer: (() -> SpeechSynthesizer)?
    private let textClient: VoiceTextClient?
    private let ttsClient: VoiceTextClient?
    private let after: (TimeInterval, @escaping () -> Void) -> Void
    private let now: () -> Date
    /// Where the socket's callbacks are brought back to.
    private let queue: DispatchQueue?

    private var configuration: Configuration?
    private var socket: VoiceSocket?
    private var speechRecognizer: SpeechRecognizer?
    private var speechSynthesizer: SpeechSynthesizer?
    private var localSttActive = false
    private var localSttPartial = ""
    private var generation = 0
    private var ready = false
    private var handle: String?
    private var usedHandle = false
    private var failures = 0
    private var cancelText: (() -> Void)?
    private var textBusy = false
    private var textGen = 0
    private var textDepth = 0
    private var chatHistory: [JSON] = []
    private var turnModelParts: [JSON] = []

    private var pendingCalls: [String: String] = [:]  // id → name
    /// For the diagnostics line: audio chunks sent, messages from Gemini,
    /// and pieces of the person's speech it transcribed, this session.
    public private(set) var audioSent = 0
    public private(set) var messagesReceived = 0
    public private(set) var heardPieces = 0
    private var awaitingReplySince: Date?
    private var modelTurn = false
    private var playing = false
    private var lastSpeech = Date.distantPast
    private var lastSupervisor = Date.distantPast
    /// Starting afresh after a refused resumption is tried once.
    private var retriedFresh = false
    private var announcements = AnnouncementQueue()
    private var outbox: [String] = []
    private var nextLine = 0
    /// Lines from the stream keep their ids, so the list doesn't redraw.
    private var lineIDs: [String: Int] = [:]
    public private(set) var panelOpen = false
    private var noticedWaiting: Set<String> = []
    /// Agent ids whose screen changed and should be pushed silently once output settles.
    private var dirtyScreens: [String: Date] = [:]
    /// Last screen tail sent to Gemini for each agent id (for deduplication).
    private var lastSentScreen: [String: String] = [:]
    private var lastSilentAt: [String: Date] = [:]
    private var silentSinceTurn = 0
    private var lastFocusedAgent: String?
    private var readingAnnouncement = false
    private var readingScreenUpdate = false
    // Bridged pure-I/O voice state: Gemini Live is strictly STT (VAD +
    // inputAudioTranscription with customVocabulary); the CLI Supervisor is the
    // only reasoning system; stateless TTS reads its exact reply aloud.
    private var sessionBridged = false
    private var bridgedWaiting = 0
    private var bridgedActivityEnded = false
    private var bridgedHeard = ""
    private var bridgedFlushScheduled = false
    private var bridgedFlushToken = 0
    private var cancelTts: (() -> Void)?
    private var ttsQueue: [String] = []
    private var ttsSpokenPrefix = ""
    private var ttsSpokenLen = 0
    private var ttsTurnId = 0
    private var activeTtsTurn = 0
    private var abortedTtsTurn = 0
    private var ttsBusy = false
    private var ttsPlaying = false
    private var ttsGen = 0

    /// Brief settle window after end-of-speech before flushing raw inputTranscription.
    public static let bridgedSettleDelay: TimeInterval = 0.25
    /// Shorter settle window when transcription text has already arrived by ACTIVITY_END.
    public static let bridgedSettleFastDelay: TimeInterval = 0.06

    /// How long without hearing the person before an announcement may go.
    public static let quietBeforeAnnouncing: TimeInterval = 1.5
    /// And without the supervisor speaking.
    public static let quietAfterSupervisor: TimeInterval = 0.5
    /// How long terminal output must settle before pushing a silent screen update.
    public static let screenSettleDelay: TimeInterval = 2.5
    /// Longest to wait for a screen read before dispatching a typed turn.
    public static let screenAttachTimeout: TimeInterval = 0.15
    /// Minimum cooldown between silent screen pushes for the same agent.
    public static let silentScreenCooldown: TimeInterval = 10
    /// Longest to show "thinking" for a reply that doesn't come.
    public static let replyTimeout: TimeInterval = 12

    /// `after` runs a block later (on the session's queue); `queue`, when
    /// given, is where socket callbacks are sent.
    public init(tools: VoiceTools,
                queue: DispatchQueue? = .main,
                now: @escaping () -> Date = Date.init,
                after: @escaping (TimeInterval, @escaping () -> Void) -> Void = { delay, block in
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: block)
                },
                textClient: VoiceTextClient? = nil,
                ttsClient: VoiceTextClient? = nil,
                makeSpeechRecognizer: (() -> SpeechRecognizer)? = nil,
                makeSpeechSynthesizer: (() -> SpeechSynthesizer)? = nil,
                makeSocket: @escaping (_ apiKey: String) -> VoiceSocket) {
        self.tools = tools
        self.queue = queue
        self.now = now
        self.after = after
        self.textClient = textClient
        self.ttsClient = ttsClient
        self.makeSpeechRecognizer = makeSpeechRecognizer
        self.makeSpeechSynthesizer = makeSpeechSynthesizer
        self.makeSocket = makeSocket
        tools.onAction = { [weak self] text in self?.append(.action, text, open: false) }
        tools.onActed = { [weak self] id in self?.scheduleScreenUpdate(id, delay: Self.screenSettleDelay) }
    }

    public var isOn: Bool { configuration != nil }

    // MARK: Starting and stopping

    public func start(_ configuration: Configuration, voiceOn: Bool = true) {
        stop()
        let hasKey = !configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !hasKey && !(voiceOn && useLocalStt) {
            setState(.error("Add your Gemini API key in Settings."))
            return
        }
        self.configuration = configuration
        self.voiceOn = voiceOn
        failures = 0
        retriedFresh = false
        handle = nil
        dirtyScreens.removeAll()
        lastSentScreen.removeAll()
        lastSilentAt.removeAll()
        silentSinceTurn = 0
        lastFocusedAgent = tools.source?.focusedAgent
        readingAnnouncement = false
        readingScreenUpdate = false
        _ = tools.update()
        if voiceOn || textClient == nil {
            connect()
        } else {
            updateState()
        }
    }

    public func stop() {
        configuration = nil
        abortTextRequest()
        abortTtsRequest()
        chatHistory.removeAll()
        dropSocket()
        handle = nil
        pendingCalls.removeAll()
        bridgedWaiting = 0
        cancelBridgedFlush()
        bridgedActivityEnded = false
        bridgedHeard = ""
        announcements = AnnouncementQueue()
        outbox.removeAll()
        dirtyScreens.removeAll()
        lastSentScreen.removeAll()
        lastSilentAt.removeAll()
        silentSinceTurn = 0
        lastFocusedAgent = nil
        readingAnnouncement = false
        readingScreenUpdate = false
        voiceOn = false
        awaitingReplySince = nil
        modelTurn = false
        if playing || state == .speaking { onInterrupted?() }
        playing = false
        closeLines()
        setState(.off)
    }

    private func dropSocket() {
        generation += 1
        ready = false
        bridgedWaiting = 0
        cancelBridgedFlush()
        bridgedActivityEnded = false
        bridgedHeard = ""
        localSttPartial = ""
        if localSttActive {
            speechRecognizer?.stop()
            localSttActive = false
        }
        socket?.close()
        socket = nil
    }

    private func localSttContext() -> (title: String, description: String) {
        let agents = tools.source?.voiceAgents ?? []
        var titles: [String] = []
        var seen = Set<String>()
        for agent in agents {
            for raw in [agent.name, agent.computer] {
                let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty, seen.insert(clean.lowercased()).inserted {
                    titles.append(clean)
                }
            }
        }
        let desc = tools.vocabulary().joined(separator: ", ")
        return (titles.joined(separator: ", "), desc)
    }

    private func triggerBridgedBargeIn() {
        if ttsBusy || ttsPlaying || !ttsQueue.isEmpty || activeTtsTurn > 0 || playing {
            abortTtsRequest()
            if playing || state == .speaking { onInterrupted?() }
            playing = false
            updateState()
        }
    }

    private func connect() {
        guard let configuration else { return }
        dropSocket()
        let current = generation
        setState(.connecting)
        let language = configuration.language.map { GeminiLive.language(code: $0) } ?? GeminiLive.language()

        if useLocalStt, let makeSpeechRecognizer {
            sessionBridged = true
            localSttActive = true
            if !configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ttsClient?.warmUp()
            }
            let recognizer = speechRecognizer ?? makeSpeechRecognizer()
            speechRecognizer = recognizer
            let ctx = localSttContext()
            recognizer.start(
                language: language.code,
                contextTitle: ctx.title,
                contextDescription: ctx.description,
                onReady: { [weak self] in
                    self?.onQueue { session in
                        guard session.generation == current, session.localSttActive else { return }
                        session.ready = true
                        session.failures = 0
                        session.retriedFresh = false
                        session.outbox.removeAll()
                        session.updateState()
                    }
                },
                onPartial: { [weak self] text in
                    self?.onQueue { session in
                        guard session.generation == current, session.localSttActive else { return }
                        session.localSttPartial = text
                        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            session.bridgedActivityEnded = false
                            session.cancelBridgedFlush()
                            session.triggerBridgedBargeIn()
                            session.lastSpeech = session.now()
                            session.silentSinceTurn = 0
                            session.heardPieces += 1
                        } else if !session.bridgedHeard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                  !session.bridgedFlushScheduled {
                            session.scheduleLocalSttFlush(delay: session.bridgedActivityEnded ? Self.bridgedSettleFastDelay : 0.6)
                        }
                        session.updateState()
                    }
                },
                onCommit: { [weak self] text in
                    self?.onQueue { session in
                        guard session.generation == current, session.localSttActive else { return }
                        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !clean.isEmpty else { return }
                        session.triggerBridgedBargeIn()
                        if !session.bridgedHeard.isEmpty && !session.bridgedHeard.hasSuffix(" ") {
                            session.bridgedHeard.append(" ")
                        }
                        session.bridgedHeard.append(clean)
                        session.localSttPartial = ""
                        session.lastSpeech = session.now()
                        session.silentSinceTurn = 0
                        session.heardPieces += 1
                        session.scheduleLocalSttFlush(delay: session.bridgedActivityEnded ? Self.bridgedSettleFastDelay : 0.6)
                        session.updateState()
                    }
                },
                onEndOfUtterance: { [weak self] probability in
                    self?.onQueue { session in
                        guard session.generation == current, session.localSttActive else { return }
                        if probability > 0.5 {
                            session.bridgedActivityEnded = true
                            if !session.bridgedHeard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                               session.localSttPartial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                session.scheduleLocalSttFlush(delay: Self.bridgedSettleFastDelay)
                            }
                        } else {
                            session.bridgedActivityEnded = false
                            session.cancelBridgedFlush()
                        }
                    }
                },
                onStatus: { [weak self] status in
                    self?.onQueue { session in
                        guard session.generation == current, session.localSttActive, !status.isEmpty else { return }
                        session.append(.notice, status, open: false)
                    }
                },
                onError: { [weak self] message in
                    self?.onQueue { session in
                        guard session.generation == current, session.localSttActive else { return }
                        session.dropSocket()
                        session.configuration = nil
                        session.voiceOn = false
                        session.append(.notice, message, open: false)
                        session.setState(.error(message))
                    }
                }
            )
            return
        }

        let socket = makeSocket(configuration.apiKey)
        self.socket = socket
        socket.open(
            onMessage: { [weak self] data in self?.onQueue { $0.received(data, generation: current) } },
            onClose: { [weak self] code, reason in self?.onQueue { $0.closed(code: code, reason: reason, generation: current) } })
        usedHandle = handle != nil
        let instruction: String
        let declarations: JSON
        sessionBridged = supervisorBridgeActive
        if sessionBridged {
            // Pure STT input layer: Gemini Live provides VAD and customVocabulary
            // inputAudioTranscription only. It gets zero tools, never reasons, and
            // any audio/text it generates is ignored; stateless TTS speaks the
            // headless CLI Supervisor's exact reply.
            instruction = "You are a silent speech transcriber. Never answer, converse, or explain. End each turn immediately in silence."
            declarations = []
            ttsClient?.warmUp()
        } else {
            var full = configuration.prompt + "\n\n" + tools.roster()
                + "\n\nNote: The roster above is only the initial snapshot when this voice session started. Call list_agents for current agent states unless a recent [crew] update just told you."
                + "\n\nAlways speak \(language.name) (\(language.code)), and expect the person to speak it too."
            if handle == nil {
                let recent = recentTranscriptContext()
                if !recent.isEmpty {
                    full += "\n\nRecent conversation context:\n\(recent)"
                }
            }
            instruction = full
            declarations = configuration.declarations ?? GeminiLive.toolDeclarations
        }
        send(GeminiLive.setup(instruction: instruction, voice: configuration.voice,
                              vocabulary: tools.vocabulary(), handle: handle,
                              declarations: declarations,
                              language: language.code,
                              outputTranscription: !sessionBridged))
    }

    private func onQueue(_ block: @escaping (VoiceSession) -> Void) {
        if let queue {
            queue.async { [weak self] in if let self { block(self) } }
        } else {
            block(self)
        }
    }

    private func send(_ message: JSON) {
        socket?.send(message.text)
    }

    private func closed(code: Int?, reason: String?, generation: Int) {
        guard generation == self.generation, configuration != nil else { return }
        let wasReady = ready
        dropSocket()
        pendingCalls.removeAll()
        awaitingReplySince = nil
        modelTurn = false
        readingAnnouncement = false
        readingScreenUpdate = false
        let reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // Refused before setup completed: a bad key, a bad setup, or a
        // handle it won't resume from.
        if !wasReady, let refusal = VoiceSession.refusal(code: code, reason: reason) {
            if usedHandle && !retriedFresh {
                handle = nil
                lastSentScreen.removeAll()
                retriedFresh = true
                append(.notice, "Couldn't resume the conversation; starting a new one.", open: false)
                connect()
                return
            }
            append(.notice, refusal, open: false)
            configuration = nil
            setState(.error(refusal))
            return
        }
        failures += 1
        let delay = min(30, pow(2, Double(failures - 1)))
        append(.notice, reason.isEmpty ? "Lost the connection. Trying again." : "Lost the connection (\(reason)). Trying again.",
               open: false)
        setState(.error("Reconnecting…"))
        let current = self.generation
        after(delay) { [weak self] in
            guard let self, self.configuration != nil, self.generation == current else { return }
            self.connect()
        }
    }

    /// A close before setup completed that trying again won't fix (1007,
    /// 1008, or a refused key), in words; nil for ones it might.
    static func refusal(code: Int?, reason: String) -> String? {
        let lower = reason.lowercased()
        let badKey = lower.contains("api key") || lower.contains("api_key") || lower.contains("unauthenticated")
            || lower.contains("permission denied")
        guard badKey || code == 1007 || code == 1008 else { return nil }
        if badKey { return "Gemini didn't accept the API key. Check it in Settings." }
        return reason.isEmpty ? "Gemini refused the session." : "Gemini refused the session: \(reason)"
    }

    // MARK: Receiving

    private func received(_ data: Data, generation: Int) {
        guard generation == self.generation else { return }
        messagesReceived += 1
        guard let events = try? GeminiLive.events(data) else { return }
        for event in events {
            guard generation == self.generation else { return }
            handle(event)
        }
    }

    private func handle(_ event: GeminiLive.Event) {
        let bridged = sessionBridged || supervisorBridgeActive
        switch event {
        case .setupComplete:
            ready = true
            failures = 0
            retriedFresh = false
            if !voiceOn || muted || paused { send(GeminiLive.audioStreamEnd) }
            if !bridged {
                if !outbox.isEmpty {
                    let queued = outbox
                    outbox.removeAll()
                    for message in queued {
                        send(GeminiLive.text(message))
                        awaitingReplySince = now()
                    }
                }
                // Surface any agents already waiting for permission/input when voice starts fresh (standalone only).
                if voiceOn && !usedHandle {
                    seedWaitingAnnouncements()
                }
                if let focused = tools.source?.focusedAgent, !focused.isEmpty, lastSentScreen[focused] == nil {
                    scheduleScreenUpdate(focused, delay: 0.3)
                }
            } else {
                outbox.removeAll()
            }
            updateState()
        case .audio(let pcm):
            if bridged {
                // Bridged mode: Gemini Live is strictly STT; never play its audio.
                scheduleBridgedFlushIfHeard()
                return
            }
            lastSupervisor = now()
            modelTurn = true
            awaitingReplySince = nil
            // Typed mode: replies are read in the transcript, not played.
            if voiceOn { onAudio?(pcm) }
            updateState()
        case .outputTranscription(let text):
            if bridged {
                scheduleBridgedFlushIfHeard()
                return
            }
            lastSupervisor = now()
            modelTurn = true
            awaitingReplySince = nil
            append(.supervisor, text)
            updateState()
        case .voiceActivityStart:
            if bridged {
                bridgedActivityEnded = false
                cancelBridgedFlush()
                if ttsBusy || ttsPlaying || !ttsQueue.isEmpty || activeTtsTurn > 0 || playing {
                    abortTtsRequest()
                    if playing || state == .speaking { onInterrupted?() }
                    playing = false
                    updateState()
                }
                lastSpeech = now()
            }
        case .voiceActivityEnd:
            if bridged {
                // Gemini Live often stays silent without sending modelTurn or
                // turnComplete; flush verbatim transcription after a brief
                // settle window for any trailing inputTranscription piece.
                bridgedActivityEnded = true
                scheduleBridgedFlush(restart: true)
            }
        case .inputTranscription(let text):
            lastSpeech = now()
            silentSinceTurn = 0
            heardPieces += 1
            if bridged {
                // Barge-in: user started speaking while stateless TTS or a streaming turn is active.
                if ttsBusy || ttsPlaying || !ttsQueue.isEmpty || activeTtsTurn > 0 || playing {
                    abortTtsRequest()
                    if playing || state == .speaking { onInterrupted?() }
                    playing = false
                    updateState()
                }
                bridgedHeard += text
                if bridgedActivityEnded {
                    scheduleBridgedFlush(restart: true)
                }
            } else {
                append(.you, text)
            }
        case .interrupted:
            modelTurn = false
            if bridged {
                abortTtsRequest()
                playing = false
            }
            onInterrupted?()
            if !bridged { closeLines() }
            updateState()
        case .generationComplete:
            break
        case .turnComplete:
            modelTurn = false
            if bridged {
                flushBridgedHeard()
            } else {
                closeLines()
            }
            updateState()
        case .toolCall(let calls):
            closeLines()
            for call in calls { run(call) }
        case .toolCallCancellation(let ids):
            for id in ids { pendingCalls[id] = nil }
            updateState()
        case .resumptionHandle(let newHandle):
            handle = newHandle
        case .goAway:
            // The server is about to close: carry on in a new session.
            if configuration != nil { connect() }
        case .error(let message):
            append(.notice, message, open: false)
        }
    }

    private func run(_ call: GeminiLive.FunctionCall) {
        pendingCalls[call.id] = call.name
        updateState()
        let current = generation
        let finish: (JSON) -> Void = { [weak self] response in
            guard let self, current == self.generation, self.pendingCalls.removeValue(forKey: call.id) != nil else { return }
            self.send(GeminiLive.toolResponse(id: call.id, name: call.name, response: response))
            // The reply comes as a turn of its own.
            self.awaitingReplySince = self.now()
            self.updateState()
        }
        if sessionBridged || supervisorBridgeActive {
            // Bridged mode declares no tools; refuse any stray tool call.
            finish(["error": "Tools are disabled in bridged voice mode."])
            return
        }
        tools.run(call.name, call.args, completion: finish)
    }

    // MARK: Audio and the person

    /// 16 kHz mono s16le PCM from the microphone, 20–100 ms at a time.
    public func sendAudio(_ pcm: Data) {
        guard ready, voiceOn, !muted, !paused, !pcm.isEmpty else { return }
        audioSent += 1
        if localSttActive {
            speechRecognizer?.pushAudio(pcm)
            return
        }
        send(GeminiLive.audio(pcm))
    }

    /// Toggles voice (microphone + speaker) on the active conversation without
    /// closing the session.
    public func setVoiceOn(_ on: Bool) {
        guard on != voiceOn else { return }
        voiceOn = on
        if on {
            abortTextRequest()
            if supervisorBridgeActive,
               !(configuration?.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                ttsClient?.warmUp()
            }
            if socket == nil && !localSttActive, configuration != nil {
                connect()
            }
        } else {
            abortTtsRequest()
            cancelBridgedFlush()
            bridgedActivityEnded = false
            bridgedHeard = ""
            if playing || state == .speaking { onInterrupted?() }
            playing = false
            if localSttActive {
                dropSocket()
            } else if ready {
                send(GeminiLive.audioStreamEnd)
            }
            syncChatHistoryFromTranscript()
        }
        updateState()
    }

    /// Sends a typed message to the supervisor, expanding `@mentions` to name
    /// the exact agent(s) and attaching the current screen tail when changed.
    /// Uses the fast streaming text client when voice is off (if configured),
    /// otherwise sends over the active Live session.
    public func sendText(_ typed: String) {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        silentSinceTurn = 0
        let agents = tools.source?.voiceAgents ?? []
        let resolved = VoiceSession.resolveMentions(text, agents: agents)
        let baseMessage = resolved.text
        // With the primary headless Supervisor, the CLI is the sole reasoning
        // system. Post directly to the shared stream and, when voice is on, read
        // the Supervisor's exact final reply aloud via stateless TTS.
        if supervisorBridgeActive {
            if !voiceOn {
                if let askStream = onAskSupervisorStreaming {
                    askStream(baseMessage) { _, _ in }
                } else {
                    onAskSupervisor?(baseMessage) { _ in }
                }
                return
            }
            forwardToSupervisor(baseMessage)
            return
        }
        append(.you, text, open: false)
        let target: VoiceAgent?
        if let firstMentioned = resolved.ids.first {
            target = agents.first { $0.id == firstMentioned }
        } else if let focused = tools.source?.focusedAgent {
            target = agents.first { $0.id == focused }
        } else {
            target = nil
        }

        let useFastText = !voiceOn && textClient != nil
        let dispatch: (String) -> Void = { [weak self] message in
            guard let self, self.isOn else { return }
            if useFastText {
                self.sendTextHTTP(message)
                return
            }
            if self.ready {
                self.send(GeminiLive.text(message))
                self.awaitingReplySince = self.now()
                self.updateState()
            } else {
                self.outbox.append(message)
            }
        }

        guard let target, let source = tools.source else {
            dispatch(baseMessage)
            return
        }
        let current = generation
        var fired = false
        let finish: ([String]?) -> Void = { [weak self] lines in
            guard !fired else { return }
            fired = true
            guard let self, self.isOn, self.generation == current else { return }
            var message = baseMessage
            let tail = VoiceTools.lastLines(lines ?? [], 30)
            if !tail.isEmpty, tail != self.lastSentScreen[target.id] {
                self.lastSentScreen[target.id] = tail
                self.dirtyScreens.removeValue(forKey: target.id)
                self.lastSilentAt.removeValue(forKey: target.id)
                message += "\n\n[crew] Current screen of \(target.name) (on \(target.computer)):\n\(tail)"
            }
            dispatch(message)
        }
        after(Self.screenAttachTimeout) { finish(nil) }
        source.readScreen(target.id, completion: finish)
    }

    private func abortTextRequest() {
        textGen += 1
        textBusy = false
        turnModelParts.removeAll()
        let cancel = cancelText
        cancelText = nil
        cancel?()
    }

    private func syncChatHistoryFromTranscript() {
        var seeded: [JSON] = []
        for line in transcript.suffix(12) {
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let role: String
            switch line.role {
            case .you: role = "user"
            case .supervisor: role = "model"
            case .action, .notice: continue
            }
            if seeded.isEmpty && role != "user" { continue }
            seeded.append(["role": .string(role), "parts": [["text": .string(text)]]])
        }
        if !seeded.isEmpty { chatHistory = seeded }
    }

    private func recentTranscriptContext() -> String {
        transcript.suffix(8).compactMap { line -> String? in
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            switch line.role {
            case .you: return "User: \(text)"
            case .supervisor: return "Supervisor: \(text)"
            case .action, .notice: return nil
            }
        }.joined(separator: "\n")
    }

    private func sendTextHTTP(_ message: String) {
        guard let configuration, textClient != nil else { return }
        abortTextRequest()
        if socket != nil && !voiceOn {
            dropSocket()
            handle = nil
        }
        chatHistory.append(["role": "user", "parts": [["text": .string(message)]]])
        if chatHistory.count > 24 { chatHistory.removeFirst(chatHistory.count - 24) }
        while let first = chatHistory.first {
            let isFuncResp = !first["parts"][0]["functionResponse"].isNull
            if first["role"].string == "user" && !isFuncResp { break }
            chatHistory.removeFirst()
        }
        textBusy = true
        textDepth = 0
        updateState()
        startTextRequest(gen: textGen, configuration: configuration)
    }

    private func startTextRequest(gen: Int, configuration: Configuration) {
        guard gen == textGen, let textClient else { return }
        let language = configuration.language.map { GeminiLive.language(code: $0) } ?? GeminiLive.language()
        let allAgents = tools.source?.voiceAgents ?? []
        var pendingBlock = ""
        for agent in allAgents where agent.state == .needsYou && !agent.observation["request"].isNull {
            pendingBlock += "\n[crew] Pending request for \(agent.name): \(agent.observation["request"].text)"
        }
        let instruction = configuration.prompt + "\n\n" + tools.roster()
            + "\n\nNote: The roster above is a live, authoritative snapshot captured right now for this turn (superseding earlier turns in this chat).\(pendingBlock)"
            + "\n\nAlways reply in \(language.name) (\(language.code))."
        let decls = GeminiLive.textDeclarations(from: configuration.declarations ?? GeminiLive.toolDeclarations)
        let body: JSON = [
            "systemInstruction": ["parts": [["text": .string(instruction)]]],
            "tools": [["functionDeclarations": decls]],
            "contents": .array(chatHistory),
            "generationConfig": ["thinkingConfig": ["thinkingLevel": "MINIMAL"]],
        ]
        turnModelParts.removeAll()
        cancelText = textClient.stream(
            apiKey: configuration.apiKey,
            body: body,
            onEvent: { [weak self] event in
                self?.onQueue { session in
                    guard session.textGen == gen else { return }
                    session.handleTextEvent(event)
                }
            },
            onComplete: { [weak self] result in
                self?.onQueue { session in
                    guard session.textGen == gen else { return }
                    session.cancelText = nil
                    session.handleTextComplete(result, gen: gen, configuration: configuration)
                }
            }
        )
    }

    private func handleTextEvent(_ event: JSON) {
        let parts = event["candidates"][0]["content"]["parts"].array
        for part in parts {
            let isThought = part["thought"].bool == true
            if let text = part["text"].string, !isThought {
                if !text.isEmpty { append(.supervisor, text) }
                if part["thoughtSignature"].isNull,
                   let lastIdx = turnModelParts.indices.last,
                   let prevText = turnModelParts[lastIdx]["text"].string,
                   turnModelParts[lastIdx]["thought"].bool != true,
                   turnModelParts[lastIdx]["thoughtSignature"].isNull {
                    turnModelParts[lastIdx] = ["text": .string(prevText + text)]
                    continue
                }
            }
            turnModelParts.append(part)
        }
    }

    private func handleTextComplete(_ result: Result<Void, Error>, gen: Int, configuration: Configuration) {
        switch result {
        case .failure(let error):
            textBusy = false
            closeLines()
            setState(.error(error.localizedDescription))
            return
        case .success:
            break
        }
        if !turnModelParts.isEmpty {
            chatHistory.append(["role": "model", "parts": .array(turnModelParts)])
        }
        let calls: [JSON] = turnModelParts.compactMap { part -> JSON? in
            let fc = part["functionCall"]
            guard !fc.isNull else { return nil }
            return fc
        }
        guard !calls.isEmpty, textDepth < 6 else {
            textBusy = false
            closeLines()
            updateState()
            if !voiceOn, socket == nil, textClient != nil, !announcements.isEmpty,
               (panelOpen || !chatHistory.isEmpty) {
                deliverTyped()
            }
            return
        }
        textDepth += 1
        var responses = Array<JSON>(repeating: .null, count: calls.count)
        var remaining = calls.count
        for (index, fc) in calls.enumerated() {
            let name = fc["name"].string ?? ""
            let args = fc["args"].isNull ? JSON.object([:]) : fc["args"]
            let callId = fc["id"].string
            tools.run(name, args) { [weak self] response in
                self?.onQueue { session in
                    guard session.textGen == gen else { return }
                    var fr: [String: JSON] = ["name": .string(name), "response": response]
                    if let callId, !callId.isEmpty { fr["id"] = .string(callId) }
                    responses[index] = ["functionResponse": .object(fr)]
                    remaining -= 1
                    if remaining == 0 {
                        session.chatHistory.append(["role": "user", "parts": .array(responses)])
                        session.startTextRequest(gen: gen, configuration: configuration)
                    }
                }
            }
        }
    }

    /// Expands `@agent` mentions into trailing `[crew]` lines so the model
    /// knows exactly which agent the person meant, matching desktop's
    /// `Voice::withMentions`.
    public static func withMentions(_ text: String, agents: [VoiceAgent]) -> String {
        resolveMentions(text, agents: agents).text
    }

    static func resolveMentions(_ text: String, agents: [VoiceAgent]) -> (text: String, ids: [String]) {
        guard !agents.isEmpty, text.contains("@") else { return (text, []) }
        // Longest names first, so "@Crew iOS" isn't taken for an agent called "Crew".
        let byLength = agents.enumerated().sorted { lhs, rhs in
            if lhs.element.name.count != rhs.element.name.count {
                return lhs.element.name.count > rhs.element.name.count
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
        let candidates = agents.map {
            NameMatcher.Candidate(id: $0.id, name: $0.name, folder: $0.folder, computer: $0.computer)
        }
        let byId = Dictionary(uniqueKeysWithValues: agents.map { ($0.id, $0) })

        var lines: [String] = []
        var ids: [String] = []
        var seen: Set<String> = []
        var index = text.startIndex
        while index < text.endIndex {
            guard text[index] == "@" else {
                index = text.index(after: index)
                continue
            }
            let precededByWord = index > text.startIndex && {
                let prev = text[text.index(before: index)]
                return prev.isLetter || prev.isNumber
            }()
            let afterAt = text.index(after: index)
            index = afterAt
            guard !precededByWord, afterAt < text.endIndex else { continue }
            let rest = text[afterAt...]

            var found: VoiceAgent?
            var typedAs = ""
            for agent in byLength where !agent.name.isEmpty {
                if rest.count >= agent.name.count {
                    let end = rest.index(rest.startIndex, offsetBy: agent.name.count)
                    let prefix = rest[..<end]
                    if prefix.compare(agent.name, options: [.caseInsensitive]) == .orderedSame {
                        let boundary = end == rest.endIndex || !(rest[end].isLetter || rest[end].isNumber)
                        if boundary {
                            found = agent
                            typedAs = String(prefix)
                            break
                        }
                    }
                }
            }
            if found == nil {
                var end = rest.startIndex
                while end < rest.endIndex {
                    let ch = rest[end]
                    if ch.isLetter || ch.isNumber || ch == "_" || ch == "." || ch == "@" || ch == "-" {
                        end = rest.index(after: end)
                    } else {
                        break
                    }
                }
                typedAs = String(rest[..<end])
                while typedAs.hasSuffix(".") || typedAs.hasSuffix("-") {
                    typedAs.removeLast()
                }
                if !typedAs.isEmpty, case .agent(let id) = NameMatcher.match(typedAs, in: candidates) {
                    found = byId[id]
                }
            }
            if let found, seen.insert(found.id).inserted {
                ids.append(found.id)
                lines.append("[crew] @\(typedAs) is the agent \(found.name) (\(found.agent), \(found.folder), on \(found.computer)).")
            }
        }
        return (lines.isEmpty ? text : text + "\n\n" + lines.joined(separator: "\n"), ids)
    }

    public func setMuted(_ muted: Bool) {
        guard muted != self.muted else { return }
        self.muted = muted
        if muted && ready && !paused {
            if localSttActive {
                speechRecognizer?.flush()
            } else {
                send(GeminiLive.audioStreamEnd)
            }
        }
        updateState()
    }

    /// Holds the conversation while something else has the audio (a call).
    public func setPaused(_ paused: Bool) {
        guard paused != self.paused else { return }
        self.paused = paused
        if paused {
            abortTtsRequest()
            if ready && !muted {
                if localSttActive {
                    speechRecognizer?.flush()
                } else {
                    send(GeminiLive.audioStreamEnd)
                }
            }
            onInterrupted?()
            playing = false
        }
        updateState()
    }

    /// The player started or finished playing the supervisor's audio.
    public func playbackChanged(playing: Bool) {
        guard playing != self.playing else { return }
        self.playing = playing
        lastSupervisor = now()
        updateState()
    }

    /// The microphone heard the person (the app's own level check), which
    /// holds announcements back as transcription does.
    public func heardSpeech() { lastSpeech = now() }

    // MARK: Agents and announcements

    /// Updates whether the Supervisor chat UI is open. When opened in typed
    /// mode, posts instant notices for any already-waiting agents not yet noticed.
    public func setPanelOpen(_ open: Bool) {
        guard open != panelOpen else { return }
        panelOpen = open
        if open && !voiceOn {
            noticeAlreadyWaiting()
        }
    }

    private func noticeAlreadyWaiting() {
        guard !supervisorBridgeActive else { return }
        let all = tools.source?.voiceAgents ?? []
        for agent in all where agent.state == .needsYou && !noticedWaiting.contains(agent.id) {
            noticedWaiting.insert(agent.id)
            let name = tools.spokenName(agent, among: all)
            let question = agent.questionText
            append(.notice, question.isEmpty ? "\(name) needs you" : "\(name) needs you: \(question)", open: false)
        }
    }

    private func seedWaitingAnnouncements() {
        let all = tools.source?.voiceAgents ?? []
        for agent in all where agent.state == .needsYou {
            let name = tools.spokenName(agent, among: all)
            let question = agent.questionText
            announcements.add(Announcement(
                id: agent.id, reason: .needsYou,
                text: question.isEmpty ? "\(name) needs you" : "\(name) needs you: \(question)"))
        }
    }

    /// The agents changed: queue what's worth announcing.
    public func agentsChanged() {
        let all = tools.source?.voiceAgents ?? []
        for agent in all where agent.state != .needsYou {
            noticedWaiting.remove(agent.id)
        }
        guard isOn else { return }
        syncBridgeMode()
        if localSttActive && ready {
            let ctx = localSttContext()
            speechRecognizer?.updateContext(title: ctx.title, description: ctx.description)
        }
        if supervisorBridgeActive {
            _ = announcements.takeItems(stillTrue: { _ in false })
            return
        }
        for announcement in tools.update() { announcements.add(announcement) }
        if !voiceOn && textClient != nil && socket == nil {
            if !panelOpen && chatHistory.isEmpty {
                _ = announcements.takeItems(stillTrue: { _ in false })
                return
            }
            if !textBusy && !readingAnnouncement {
                deliverTyped()
            }
            return
        }
        focusChanged()
        deliver()
    }

    /// Delivers announcements in typed mode (voice off, no Live socket):
    /// always posts instant transcript notices, then runs a fast streaming
    /// text summary with a 150ms-bounded screen tail for every announced agent
    /// so both `needsYou` and `done` updates say concisely what happened.
    private func deliverTyped() {
        if supervisorBridgeActive {
            _ = announcements.takeItems(stillTrue: { _ in false })
            return
        }
        guard !textBusy, !readingAnnouncement, !announcements.isEmpty else { return }
        let ordered = announcements.takeItems(stillTrue: tools.stillTrue)
        guard !ordered.isEmpty else { return }
        let baseText = ordered.map { "[crew] " + $0.text }.joined(separator: "\n")
        append(.notice, ordered.map(\.text).joined(separator: "\n"), open: false)
        for item in ordered where item.reason == .needsYou {
            noticedWaiting.insert(item.id)
        }
        guard textClient != nil, let source = tools.source else { return }

        var targets: [(id: String, agent: VoiceAgent?)] = []
        var seen = Set<String>()
        for item in ordered {
            guard !seen.contains(item.id), targets.count < 4 else { continue }
            seen.insert(item.id)
            targets.append((item.id, source.voiceAgents.first { $0.id == item.id }))
        }
        guard !targets.isEmpty else { return }

        readingAnnouncement = true
        let current = generation
        var screens = Array<[String]?>(repeating: nil, count: targets.count)
        var remaining = targets.count
        var fired = false
        let finish: () -> Void = { [weak self] in
            guard !fired else { return }
            fired = true
            guard let self else { return }
            self.readingAnnouncement = false
            guard self.isOn, !self.voiceOn, !self.textBusy, self.generation == current else { return }
            var payload = baseText
            for (index, target) in targets.enumerated() {
                if let agent = target.agent, agent.state == .needsYou, !agent.observation["request"].isNull {
                    payload += "\n[crew] Pending request for \(agent.name): \(agent.observation["request"].text)"
                }
                let tail = VoiceTools.lastLines(screens[index] ?? [], 30)
                if !tail.isEmpty {
                    self.lastSentScreen[target.id] = tail
                    let label = (target.agent?.name.isEmpty == false) ? target.agent!.name : target.id
                    let wherePart = (target.agent?.computer.isEmpty == false) ? " (on \(target.agent!.computer))" : ""
                    payload += "\n\n[crew] Current screen of \(label)\(wherePart):\n\(tail)"
                }
            }
            self.sendTextHTTP(payload)
        }
        after(Self.screenAttachTimeout) { finish() }
        for (index, target) in targets.enumerated() {
            source.readScreen(target.id) { lines in
                guard !fired else { return }
                screens[index] = lines
                remaining -= 1
                if remaining == 0 {
                    finish()
                }
            }
        }
    }

    /// Rendered terminal output changed for agent `id`. Schedules a debounced
    /// silent screen update if it's the focused or most recently acted-on agent.
    public func screenChanged(_ id: String) {
        guard isOn, !id.isEmpty, !supervisorBridgeActive else { return }
        if id == tools.source?.focusedAgent || id == tools.lastActedOn {
            scheduleScreenUpdate(id, delay: Self.screenSettleDelay)
        }
    }

    /// The focused agent changed: schedule a brief silent screen update for the
    /// newly focused agent so the supervisor sees what's on screen.
    public func focusChanged() {
        guard isOn, !supervisorBridgeActive else { return }
        let focused = tools.source?.focusedAgent
        guard focused != lastFocusedAgent else { return }
        lastFocusedAgent = focused
        if let focused, !focused.isEmpty {
            lastSilentAt.removeValue(forKey: focused)
            silentSinceTurn = 0
            scheduleScreenUpdate(focused, delay: 0.3)
        }
    }

    private func scheduleScreenUpdate(_ id: String, delay: TimeInterval) {
        guard isOn, !id.isEmpty else { return }
        dirtyScreens[id] = now().addingTimeInterval(delay)
    }

    /// Call often (every quarter second): delivers announcements when the
    /// moment comes, pushes settled silent screen updates, and gives up on
    /// replies that don't.
    public func tick() {
        syncBridgeMode()
        if let since = awaitingReplySince, pendingCalls.isEmpty, bridgedWaiting == 0, !ttsBusy,
           now().timeIntervalSince(since) > VoiceSession.replyTimeout {
            awaitingReplySince = nil
            updateState()
        }
        deliver()
        flushScreenUpdates()
    }

    private func syncBridgeMode() {
        guard isOn, (socket != nil || localSttActive), ready, pendingCalls.isEmpty, bridgedWaiting == 0 else { return }
        guard sessionBridged != supervisorBridgeActive || localSttActive != useLocalStt else { return }
        abortTtsRequest()
        handle = nil
        lastSentScreen.removeAll()
        if playing || state == .speaking { onInterrupted?() }
        playing = false
        if !useLocalStt, (configuration?.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
            dropSocket()
            configuration = nil
            voiceOn = false
            setState(.error("Add your Gemini API key in Settings."))
            return
        }
        connect()
    }

    private func scheduleLocalSttFlush(delay: TimeInterval) {
        bridgedFlushScheduled = true
        bridgedFlushToken += 1
        let token = bridgedFlushToken
        after(delay) { [weak self] in
            guard let self, self.bridgedFlushToken == token else { return }
            self.flushBridgedHeard()
        }
    }

    private func cancelBridgedFlush() {
        bridgedFlushScheduled = false
        bridgedFlushToken += 1
    }

    private func scheduleBridgedFlush(restart: Bool) {
        if !restart && bridgedFlushScheduled { return }
        bridgedFlushScheduled = true
        bridgedFlushToken += 1
        let token = bridgedFlushToken
        let delay = bridgedHeard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? Self.bridgedSettleDelay : Self.bridgedSettleFastDelay
        after(delay) { [weak self] in
            guard let self, self.bridgedFlushToken == token else { return }
            self.flushBridgedHeard()
        }
    }

    private func scheduleBridgedFlushIfHeard() {
        guard !bridgedHeard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        scheduleBridgedFlush(restart: false)
    }

    private func flushBridgedHeard() {
        cancelBridgedFlush()
        bridgedActivityEnded = false
        let heard = bridgedHeard.trimmingCharacters(in: .whitespacesAndNewlines)
        bridgedHeard = ""
        guard !heard.isEmpty, supervisorBridgeActive else { return }
        forwardToSupervisor(heard)
    }

    private static func isAbbreviationBoundary(_ segment: String) -> Bool {
        let low = segment.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if low.count < 12 { return true }
        let abbrevs = ["mr.", "mrs.", "ms.", "dr.", "st.", "vs.", "e.g.", "i.e.", "etc."]
        for abbr in abbrevs where low.hasSuffix(abbr) {
            if low.count == abbr.count { return true }
            let prev = low[low.index(low.endIndex, offsetBy: -abbr.count - 1)]
            if !prev.isLetter && !prev.isNumber { return true }
        }
        return false
    }

    /// Extracts complete sentences from a streaming reply (or the remainder on final)
    /// so stateless TTS can start speaking sentence 1 while later sentences still stream.
    private static func takeSpeakableSentences(_ fullText: String, consumed: inout Int, isFinal: Bool) -> [String] {
        let chars = Array(fullText)
        if consumed > chars.count { consumed = chars.count }
        if isFinal {
            let rest = String(chars[consumed...]).trimmingCharacters(in: .whitespacesAndNewlines)
            consumed = chars.count
            return rest.isEmpty ? [] : [rest]
        }
        var out: [String] = []
        var pos = consumed
        var i = consumed
        while i < chars.count {
            let ch = chars[i]
            var split = false
            if ch == "\n" {
                let candidate = String(chars[pos..<i]).trimmingCharacters(in: .whitespacesAndNewlines)
                split = candidate.count >= 12
            } else if (ch == "." || ch == "!" || ch == "?"), i + 1 < chars.count, chars[i + 1].isWhitespace {
                let candidate = String(chars[pos...i]).trimmingCharacters(in: .whitespacesAndNewlines)
                split = !candidate.isEmpty && (ch != "." || !isAbbreviationBoundary(candidate))
            }
            if split {
                var end = i + 1
                while end < chars.count && chars[end].isWhitespace { end += 1 }
                let sentence = String(chars[pos..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !sentence.isEmpty { out.append(sentence) }
                pos = end
                i = end
                continue
            }
            i += 1
        }
        consumed = pos
        return out
    }

    private func forwardToSupervisor(_ message: String) {
        let clean = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, supervisorBridgeActive else { return }
        ttsClient?.warmUp()
        let current = generation
        ttsTurnId += 1
        let turnId = ttsTurnId
        bridgedWaiting += 1
        updateState()
        let onUpdate: (String, Bool) -> Void = { [weak self] text, isFinal in
            self?.onQueue { session in
                guard session.generation == current else { return }
                if isFinal && session.bridgedWaiting > 0 { session.bridgedWaiting -= 1 }
                guard session.isOn, session.voiceOn, session.supervisorBridgeActive else {
                    session.updateState()
                    return
                }
                session.handleSupervisorUpdate(turnId: turnId, text: text, isFinal: isFinal)
            }
        }
        if let askStream = onAskSupervisorStreaming {
            askStream(clean, onUpdate)
        } else if let ask = onAskSupervisor {
            ask(clean) { reply in onUpdate(reply, true) }
        }
    }

    private func handleSupervisorUpdate(turnId: Int, text: String, isFinal: Bool) {
        if turnId == abortedTtsTurn { return }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            updateState()
            return
        }
        if turnId != activeTtsTurn {
            abortTtsRequest()
            if playing || state == .speaking { onInterrupted?() }
            playing = false
            activeTtsTurn = turnId
            ttsSpokenLen = 0
            ttsSpokenPrefix = ""
        } else if !ttsSpokenPrefix.isEmpty && !text.hasPrefix(ttsSpokenPrefix) {
            // Streaming reply was replaced (e.g. after a tool call reset partial text).
            abortTtsRequest()
            if playing || state == .speaking { onInterrupted?() }
            playing = false
            activeTtsTurn = turnId
            ttsSpokenLen = 0
            ttsSpokenPrefix = ""
        }
        let chunks = Self.takeSpeakableSentences(text, consumed: &ttsSpokenLen, isFinal: isFinal)
        ttsSpokenPrefix = String(text.prefix(ttsSpokenLen))
        ttsQueue.append(contentsOf: chunks)
        if !ttsBusy && !ttsQueue.isEmpty {
            pumpTtsQueue()
        } else {
            updateState()
        }
    }

    private func abortTtsRequest() {
        ttsGen += 1
        if activeTtsTurn > 0 { abortedTtsTurn = activeTtsTurn }
        activeTtsTurn = 0
        ttsBusy = false
        ttsPlaying = false
        ttsQueue.removeAll()
        ttsSpokenLen = 0
        ttsSpokenPrefix = ""
        let cancel = cancelTts
        cancelTts = nil
        cancel?()
        speechSynthesizer?.cancel()
    }

    private func speakTts(_ text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        abortTtsRequest()
        if playing || state == .speaking { onInterrupted?() }
        playing = false
        guard !clean.isEmpty else {
            updateState()
            return
        }
        ttsQueue.append(clean)
        pumpTtsQueue()
    }

    private var useLocalTts: Bool { makeSpeechSynthesizer != nil }

    private func pumpTtsQueue() {
        guard !ttsBusy, !ttsQueue.isEmpty else {
            updateState()
            return
        }
        guard isOn, voiceOn, !paused, let configuration else {
            ttsQueue.removeAll()
            updateState()
            return
        }
        if useLocalTts {
            let clean = ttsQueue.removeFirst().trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.isEmpty {
                pumpTtsQueue()
                return
            }
            if speechSynthesizer == nil {
                speechSynthesizer = makeSpeechSynthesizer?()
            }
            guard let synth = speechSynthesizer else {
                ttsQueue.removeAll()
                updateState()
                return
            }
            ttsGen += 1
            let gen = ttsGen
            ttsBusy = true
            updateState()
            synth.synthesize(
                text: clean,
                voice: configuration.voice,
                speed: 1.0,
                onChunk: { [weak self] pcm in
                    self?.onQueue { session in
                        guard session.ttsGen == gen, session.voiceOn, !pcm.isEmpty else { return }
                        session.lastSupervisor = session.now()
                        session.ttsPlaying = true
                        session.onAudio?(pcm)
                        session.updateState()
                    }
                },
                onStatus: { [weak self] text in
                    self?.onQueue { session in
                        guard !text.isEmpty else { return }
                        session.append(.notice, text, open: false)
                    }
                },
                onComplete: { [weak self] result in
                    self?.onQueue { session in
                        guard session.ttsGen == gen else { return }
                        session.ttsBusy = false
                        if case .failure(let error) = result {
                            session.ttsQueue.removeAll()
                            session.ttsPlaying = false
                            session.append(.notice, "Couldn't speak reply: \(error.localizedDescription)", open: false)
                            session.updateState()
                            return
                        }
                        if !session.ttsQueue.isEmpty {
                            session.pumpTtsQueue()
                            return
                        }
                        session.ttsPlaying = false
                        session.updateState()
                    }
                }
            )
            return
        }
        guard let ttsClient,
              !configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            ttsQueue.removeAll()
            updateState()
            return
        }
        let clean = ttsQueue.removeFirst().trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty {
            pumpTtsQueue()
            return
        }
        ttsGen += 1
        let gen = ttsGen
        ttsBusy = true
        updateState()
        let body = GeminiLive.ttsBody(text: clean, voice: configuration.voice)
        cancelTts = ttsClient.stream(
            apiKey: configuration.apiKey,
            body: body,
            onEvent: { [weak self] event in
                self?.onQueue { session in
                    guard session.ttsGen == gen else { return }
                    session.handleTtsEvent(event)
                }
            },
            onComplete: { [weak self] result in
                self?.onQueue { session in
                    guard session.ttsGen == gen else { return }
                    session.cancelTts = nil
                    session.ttsBusy = false
                    if case .failure(let error) = result {
                        session.ttsQueue.removeAll()
                        session.ttsPlaying = false
                        let msg = error.localizedDescription
                        if msg.lowercased().contains("api key") {
                            session.configuration = nil
                            session.setState(.error(msg))
                            return
                        }
                        session.append(.notice, "Couldn't speak reply: \(msg)", open: false)
                        session.updateState()
                        return
                    }
                    if !session.ttsQueue.isEmpty {
                        // Pipeline the next sentence while VoiceAudio is still playing the current buffer.
                        session.pumpTtsQueue()
                        return
                    }
                    session.ttsPlaying = false
                    session.updateState()
                }
            }
        )
    }

    private func handleTtsEvent(_ event: JSON) {
        let parts = event["candidates"][0]["content"]["parts"].array
        for part in parts {
            let inline = part["inlineData"]
            guard let mime = inline["mimeType"].string,
                  let base64 = inline["data"].string,
                  let raw = Data(base64Encoded: base64),
                  let pcm = GeminiLive.extractPCM(mimeType: mime, data: raw),
                  !pcm.isEmpty else { continue }
            lastSupervisor = now()
            ttsPlaying = true
            if voiceOn && !paused { onAudio?(pcm) }
            updateState()
        }
    }

    /// Whether an announcement may go now: connected, quiet, and the person
    /// hasn't spoken for a moment.
    private var canAnnounce: Bool {
        ready && !paused && !playing && !modelTurn && pendingCalls.isEmpty && awaitingReplySince == nil
            && now().timeIntervalSince(lastSpeech) >= VoiceSession.quietBeforeAnnouncing
            && now().timeIntervalSince(lastSupervisor) >= VoiceSession.quietAfterSupervisor
    }

    private func deliver() {
        if supervisorBridgeActive {
            _ = announcements.takeItems(stillTrue: { _ in false })
            return
        }
        guard !announcements.isEmpty, canAnnounce, !readingAnnouncement else { return }
        let ordered = announcements.takeItems(stillTrue: tools.stillTrue)
        guard !ordered.isEmpty else { return }
        let baseText = ordered.map { "[crew] " + $0.text }.joined(separator: "\n")
        append(.notice, ordered.map(\.text).joined(separator: "\n"), open: false)

        guard let source = tools.source else {
            send(GeminiLive.text(baseText))
            awaitingReplySince = now()
            updateState()
            return
        }
        var targets: [(id: String, agent: VoiceAgent?)] = []
        var seen = Set<String>()
        for item in ordered {
            guard !seen.contains(item.id), targets.count < 4 else { continue }
            seen.insert(item.id)
            targets.append((item.id, source.voiceAgents.first { $0.id == item.id }))
        }
        guard !targets.isEmpty else {
            send(GeminiLive.text(baseText))
            awaitingReplySince = now()
            updateState()
            return
        }
        readingAnnouncement = true
        let current = generation
        var screens = Array<[String]?>(repeating: nil, count: targets.count)
        var remaining = targets.count
        for (index, target) in targets.enumerated() {
            source.readScreen(target.id) { [weak self] lines in
                guard let self else { return }
                screens[index] = lines
                remaining -= 1
                guard remaining == 0 else { return }
                self.readingAnnouncement = false
                guard self.ready, self.generation == current else { return }
                var payload = baseText
                for (i, t) in targets.enumerated() {
                    if let agent = t.agent, agent.state == .needsYou, !agent.observation["request"].isNull {
                        let request = agent.observation["request"]
                        payload += "\n[crew] Pending request for \(agent.name): \(request.text)"
                    }
                    let tail = VoiceTools.lastLines(screens[i] ?? [], 30)
                    if !tail.isEmpty {
                        self.lastSentScreen[t.id] = tail
                        self.dirtyScreens.removeValue(forKey: t.id)
                        let label = (t.agent?.name.isEmpty == false) ? t.agent!.name : t.id
                        let wherePart = (t.agent?.computer.isEmpty == false) ? " (on \(t.agent!.computer))" : ""
                        payload += "\n\n[crew] Current screen of \(label)\(wherePart):\n\(tail)"
                    }
                }
                self.send(GeminiLive.text(payload))
                self.awaitingReplySince = self.now()
                self.updateState()
            }
        }
    }

    private func flushScreenUpdates() {
        if supervisorBridgeActive {
            dirtyScreens.removeAll()
            return
        }
        guard ready, !paused, !playing, !modelTurn, pendingCalls.isEmpty, awaitingReplySince == nil,
              !readingAnnouncement, !readingScreenUpdate, !dirtyScreens.isEmpty else { return }
        guard silentSinceTurn < 3 else { return }
        let currentTime = now()
        guard let readyId = dirtyScreens.first(where: { id, due in
            guard due <= currentTime else { return false }
            if let last = lastSilentAt[id], currentTime.timeIntervalSince(last) < Self.silentScreenCooldown {
                return false
            }
            return true
        })?.key else { return }
        dirtyScreens.removeValue(forKey: readyId)
        guard let source = tools.source,
              let target = source.voiceAgents.first(where: { $0.id == readyId }) else { return }
        readingScreenUpdate = true
        let current = generation
        source.readScreen(readyId) { [weak self] lines in
            guard let self else { return }
            self.readingScreenUpdate = false
            guard self.ready, self.generation == current else { return }
            var tail = VoiceTools.lastLines(lines ?? [], 15)
            if tail.count > 1200 { tail = String(tail.suffix(1200)) }
            guard !tail.isEmpty, tail != self.lastSentScreen[target.id] else { return }
            self.lastSentScreen[target.id] = tail
            self.lastSilentAt[target.id] = self.now()
            self.silentSinceTurn += 1
            self.send(GeminiLive.context("[crew] Screen update for \(target.name) (on \(target.computer)):\n\(tail)"))
        }
    }

    public var pendingAnnouncements: Int { announcements.items.count }

    // MARK: State and transcript

    private func updateState() {
        guard configuration != nil else { return }
        if textBusy {
            setState(.thinking)
            return
        }
        guard socket != nil || localSttActive else {
            setState(.off)
            return
        }
        if !ready {
            setState(.connecting)
        } else if playing || ttsPlaying {
            setState(.speaking)
        } else if !pendingCalls.isEmpty || bridgedWaiting > 0 || ttsBusy || !ttsQueue.isEmpty || awaitingReplySince != nil || modelTurn {
            setState(.thinking)
        } else {
            setState(.listening)
        }
    }

    private func setState(_ state: VoiceState) {
        guard state != self.state else { return }
        self.state = state
        onState?(state)
    }

    private func append(_ role: VoiceLine.Role, _ text: String, open: Bool = true) {
        var finished: [VoiceLine] = []
        if open, let last = transcript.indices.last, transcript[last].open, transcript[last].role == role {
            transcript[last].text += text
        } else {
            // A new line from the other side closes the one before.
            if let last = transcript.indices.last, transcript[last].open {
                transcript[last].open = false
                finished.append(transcript[last])
            }
            let trimmed = open ? text.drop(while: { $0 == " " }) : Substring(text)
            let line = VoiceLine(id: nextLine, role: role, text: String(trimmed), open: open)
            transcript.append(line)
            nextLine += 1
            if transcript.count > 500 { transcript.removeFirst(transcript.count - 500) }
            if !open { finished.append(line) }
        }
        onTranscript?()
        finish(finished)
    }

    private func closeLines() {
        if let last = transcript.indices.last, transcript[last].open {
            transcript[last].open = false
            onTranscript?()
            finish([transcript[last]])
        }
    }

    private func finish(_ lines: [VoiceLine]) {
        for line in lines where line.role != .notice && line.key == nil
            && !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            onLine?(line)
        }
    }

    public func clearTranscript() {
        transcript.removeAll()
        onTranscript?()
    }

    /// The conversation as the Supervisor's stream has it, whichever device
    /// it was on; what's still being said here stays at the end, and so do
    /// Crew's own notices since the stream's last line.
    public func adoptTranscript(_ entries: [JSON]) {
        var lines: [VoiceLine] = []
        for entry in entries {
            guard let role = VoiceLine.role(entry["kind"].string ?? ""), let key = entry["key"].string else { continue }
            let id = lineIDs[key] ?? {
                defer { nextLine += 1 }
                return nextLine
            }()
            lineIDs[key] = id
            var line = VoiceLine(id: id, role: role, text: entry["text"].string ?? "", open: false)
            line.at = entry["at"].number ?? line.at
            line.key = key
            line.images = entry["images"].array.compactMap { item -> String? in
                if let s = item.string, !s.isEmpty { return s }
                if let p = item["path"].string, !p.isEmpty { return p }
                return nil
            }
            lines.append(line)
        }
        let newest = lines.last?.at ?? 0
        let local = transcript.filter { $0.key == nil && ($0.open || ($0.role == .notice && $0.at >= newest)) }
        lines.append(contentsOf: local)
        if lines.count > 500 { lines.removeFirst(lines.count - 500) }
        guard lines != transcript else { return }
        transcript = lines
        onTranscript?()
    }
}
