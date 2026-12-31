import Foundation

/// What the mic button shows.
public enum VoiceState: Equatable, Sendable {
    case off
    case connecting
    case listening
    /// On-device TTS audio is playing.
    case speaking
    /// Waiting on the Supervisor/agent reply or synthesizing speech.
    case thinking
    case error(String)
}

/// A line of the transcript.
public struct VoiceLine: Identifiable, Equatable, Sendable {
    public enum Role: Sendable {
        case you
        case supervisor
        case action
        case notice
    }

    public let id: Int
    public var role: Role
    public var text: String
    var open: Bool
    /// When it was said, in milliseconds since 1970.
    public var at: Double = (Date().timeIntervalSince1970 * 1000).rounded()
    /// Its key in the Supervisor's stream, once it's there.
    public var key: String?
    /// Remote paths of any images attached to this message.
    public var images: [String] = []

    /// Its kind in the stream, matching desktop (src/voice.cpp).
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

/// Local voice controller for Crew iOS:
/// on-device TinyASR for speech-to-text, crewd Supervisor or focused agent for
/// reasoning, and on-device Kokoro-82M for speech synthesis (zero cloud voice APIs).
public final class VoiceSession {
    public struct Configuration: Equatable, Sendable {
        public var voice: String
        /// BCP-47, such as "en-GB"; nil follows the device's.
        public var language: String?

        public init(voice: String = VoiceCatalog.defaultVoice, language: String? = nil) {
            self.voice = voice
            self.language = language
        }
    }

    public let tools: VoiceTools
    public private(set) var state: VoiceState = .off
    public private(set) var transcript: [VoiceLine] = []
    public private(set) var muted = false
    /// Audio is held: a phone call, or Siri.
    public private(set) var paused = false
    public private(set) var voiceOn = false
    public private(set) var panelOpen = false

    public var onState: ((VoiceState) -> Void)?
    public var onTranscript: (() -> Void)?
    public var onLine: ((VoiceLine) -> Void)?
    /// Forwards spoken/typed requests to the headless crewd Supervisor or direct session.
    public var onAskSupervisor: ((_ message: String, _ reply: @escaping (String) -> Void) -> Void)?
    /// Streaming variant: invoked with progressive text (`isFinal == false`) and once
    /// with the final reply (`isFinal == true`) so Kokoro TTS pipelines sentence-by-sentence.
    public var onAskSupervisorStreaming: ((_ message: String, _ update: @escaping (_ text: String, _ isFinal: Bool) -> Void) -> Void)?
    public var useSupervisorBridge: (() -> Bool)?
    /// 24 kHz mono s16le PCM to play, in order.
    public var onAudio: ((Data) -> Void)?
    /// Barge-in: stop playing and drop queued speech.
    public var onInterrupted: (() -> Void)?

    /// Diagnostics counters for the voice stage.
    public private(set) var audioSent = 0
    public private(set) var heardPieces = 0

    private let makeSpeechRecognizer: () -> SpeechRecognizer
    private let makeSpeechSynthesizer: () -> SpeechSynthesizer
    private let after: (TimeInterval, @escaping () -> Void) -> Void
    private let now: () -> Date
    private let queue: DispatchQueue?

    private var configuration: Configuration?
    private var speechRecognizer: SpeechRecognizer?
    private var speechSynthesizer: SpeechSynthesizer?
    private var localSttActive = false
    private var localSttPartial = ""
    private var generation = 0
    private var ready = false
    private var playing = false

    private var bridgedWaiting = 0
    private var bridgedHeard = ""
    private var bridgedFlushScheduled = false
    private var bridgedFlushToken = 0

    private var ttsQueue: [String] = []
    private var ttsSpokenPrefix = ""
    private var ttsSpokenLen = 0
    private var ttsTurnId = 0
    private var activeTtsTurn = 0
    private var abortedTtsTurn = 0
    private var ttsBusy = false
    private var ttsPlaying = false
    private var ttsGen = 0

    private var nextLine = 0
    private var lineIDs: [String: Int] = [:]

    public static let bridgedSettleFastDelay: TimeInterval = 0.06

    private var supervisorBridgeActive: Bool {
        (onAskSupervisorStreaming != nil || onAskSupervisor != nil) && (useSupervisorBridge?() ?? true)
    }

    public init(tools: VoiceTools,
                queue: DispatchQueue? = .main,
                now: @escaping () -> Date = Date.init,
                after: @escaping (TimeInterval, @escaping () -> Void) -> Void = { delay, block in
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: block)
                },
                makeSpeechRecognizer: @escaping () -> SpeechRecognizer,
                makeSpeechSynthesizer: @escaping () -> SpeechSynthesizer) {
        self.tools = tools
        self.queue = queue
        self.now = now
        self.after = after
        self.makeSpeechRecognizer = makeSpeechRecognizer
        self.makeSpeechSynthesizer = makeSpeechSynthesizer
    }

    public var isOn: Bool { configuration != nil }

    // MARK: Starting and stopping

    public func start(_ configuration: Configuration, voiceOn: Bool = true) {
        stop()
        guard supervisorBridgeActive else {
            setState(.error("Connect to a computer running Crew to use voice."))
            return
        }
        self.configuration = configuration
        self.voiceOn = voiceOn
        if voiceOn {
            startLocalStt()
        } else {
            ready = true
        }
        updateState()
    }

    public func stop() {
        generation += 1
        abortTtsRequest()
        stopLocalStt()
        configuration = nil
        voiceOn = false
        ready = false
        playing = false
        bridgedWaiting = 0
        cancelBridgedFlush()
        bridgedHeard = ""
        closeLines()
        setState(.off)
    }

    public func setVoiceOn(_ on: Bool) {
        guard configuration != nil, on != voiceOn else { return }
        voiceOn = on
        if on {
            guard supervisorBridgeActive else {
                voiceOn = false
                setState(.error("Connect to a computer running Crew to use voice."))
                return
            }
            startLocalStt()
        } else {
            abortTtsRequest()
            stopLocalStt()
            if playing || state == .speaking { onInterrupted?() }
            playing = false
            configuration = nil
            setState(.off)
            return
        }
        updateState()
    }

    public func setPanelOpen(_ open: Bool) {
        panelOpen = open
    }

    public func setMuted(_ muted: Bool) {
        guard muted != self.muted else { return }
        self.muted = muted
        if muted && localSttActive && ready {
            speechRecognizer?.flush()
        }
    }

    public func setPaused(_ paused: Bool) {
        guard paused != self.paused else { return }
        self.paused = paused
        if paused {
            abortTtsRequest()
            if localSttActive && ready { speechRecognizer?.flush() }
            if playing || state == .speaking { onInterrupted?() }
            playing = false
        }
        updateState()
    }

    // MARK: Audio & Text I/O

    public func sendAudio(_ pcm: Data) {
        guard isOn, voiceOn, ready, !muted, !paused, localSttActive, let recognizer = speechRecognizer else { return }
        audioSent += 1
        recognizer.pushAudio(pcm)
    }

    public func heardSpeech() {
        // Local TinyASR partial/commit callbacks drive barge-in directly.
    }

    public func playbackChanged(playing: Bool) {
        guard playing != self.playing else { return }
        self.playing = playing
        updateState()
    }

    public func sendText(_ text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        guard supervisorBridgeActive else {
            setState(.error("Connect to a computer running Crew to use the Supervisor."))
            return
        }
        let expanded = Self.withMentions(clean, agents: tools.source?.voiceAgents ?? [])
        forwardToSupervisor(expanded)
    }

    public func agentsChanged() {
        if localSttActive, ready {
            let ctx = localSttContext()
            speechRecognizer?.updateContext(title: ctx.title, description: ctx.description)
        }
    }

    public func screenChanged(_ id: String) {}
    public func focusChanged() {}
    public func tick() {}

    /// Expands `@name` mentions into a `[crew] Mentioned agents: …` header.
    public static func withMentions(_ text: String, agents: [VoiceAgent]) -> String {
        let sorted = agents.sorted { $0.name.count > $1.name.count }
        let chars = Array(text)
        var matched: [String] = []
        var ids: Set<String> = []
        for i in chars.indices where chars[i] == "@" {
            if i > 0, (chars[i - 1].isLetter || chars[i - 1].isNumber || chars[i - 1] == "_") {
                continue
            }
            let rest = String(chars[(i + 1)...])
            let lowerRest = rest.lowercased()
            var hit: VoiceAgent?
            for agent in sorted where !agent.name.isEmpty {
                let lowerName = agent.name.lowercased()
                guard lowerRest.hasPrefix(lowerName) else { continue }
                let end = lowerName.count
                if end < rest.count {
                    let next = rest[rest.index(rest.startIndex, offsetBy: end)]
                    if next.isLetter || next.isNumber || next == "_" { continue }
                }
                hit = agent
                break
            }
            if hit == nil {
                var word = ""
                for ch in rest {
                    if ch.isLetter || ch.isNumber || ch == "-" || ch == "_" {
                        word.append(ch)
                    } else {
                        break
                    }
                }
                if !word.isEmpty {
                    let candidates = agents.map {
                        NameMatcher.Candidate(id: $0.id, name: $0.name, folder: $0.folder, computer: $0.computer)
                    }
                    if case .agent(let id) = NameMatcher.match(word, in: candidates) {
                        hit = agents.first { $0.id == id }
                    }
                }
            }
            if let hit, ids.insert(hit.id).inserted {
                matched.append("\(hit.name) (\(hit.id), on \(hit.computer), \(hit.state.rawValue))")
            }
        }
        guard !matched.isEmpty else { return text }
        return "[crew] Mentioned agents: \(matched.joined(separator: "; "))\n\(text)"
    }

    // MARK: Local STT (TinyASR)

    private func localSttContext() -> (title: String, description: String) {
        let agents = tools.source?.voiceAgents ?? []
        var names: [String] = []
        var computers: [String] = []
        for a in agents {
            if !a.name.isEmpty && !names.contains(a.name) { names.append(a.name) }
            if !a.computer.isEmpty && !computers.contains(a.computer) { computers.append(a.computer) }
        }
        return (names.joined(separator: ", "), computers.joined(separator: ", "))
    }

    private func stopLocalStt() {
        localSttPartial = ""
        if localSttActive {
            speechRecognizer?.stop()
        }
        localSttActive = false
    }

    private func startLocalStt() {
        guard let configuration else { return }
        stopLocalStt()
        generation += 1
        let gen = generation
        ready = false
        localSttActive = true
        if speechRecognizer == nil {
            speechRecognizer = makeSpeechRecognizer()
        }
        let lang = (configuration.language.map { VoiceCatalog.language(code: $0) } ?? VoiceCatalog.language()).code
        let ctx = localSttContext()
        speechRecognizer?.start(
            language: lang,
            contextTitle: ctx.title,
            contextDescription: ctx.description,
            onReady: { [weak self] in
                self?.onQueue { session in
                    guard session.generation == gen, session.localSttActive else { return }
                    session.ready = true
                    session.updateState()
                }
            },
            onPartial: { [weak self] text in
                self?.onQueue { session in
                    guard session.generation == gen, session.localSttActive, session.voiceOn else { return }
                    session.localSttPartial = text
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        session.heardPieces += 1
                        session.cancelBridgedFlush()
                        session.triggerBargeIn()
                    }
                }
            },
            onCommit: { [weak self] text in
                self?.onQueue { session in
                    guard session.generation == gen, session.localSttActive, session.voiceOn else { return }
                    let piece = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !piece.isEmpty else { return }
                    session.heardPieces += 1
                    session.triggerBargeIn()
                    if !session.bridgedHeard.isEmpty && !session.bridgedHeard.hasSuffix(" ") {
                        session.bridgedHeard += " "
                    }
                    session.bridgedHeard += piece
                    session.localSttPartial = ""
                }
            },
            onEndOfUtterance: { [weak self] probability in
                self?.onQueue { session in
                    guard session.generation == gen, session.localSttActive, session.voiceOn else { return }
                    if probability > 0.5 {
                        if !session.bridgedHeard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            session.scheduleLocalSttFlush(delay: Self.bridgedSettleFastDelay)
                        }
                    } else {
                        // Mid-thought pause: hold until the speaker finishes their sentence.
                        session.cancelBridgedFlush()
                    }
                }
            },
            onStatus: { [weak self] text in
                self?.onQueue { session in
                    guard session.generation == gen, session.localSttActive, !text.isEmpty else { return }
                    session.append(.notice, text, open: false)
                }
            },
            onError: { [weak self] reason in
                self?.onQueue { session in
                    guard session.generation == gen, session.localSttActive else { return }
                    session.stopLocalStt()
                    session.configuration = nil
                    session.voiceOn = false
                    session.append(.notice, reason, open: false)
                    session.setState(.error(reason))
                }
            }
        )
        updateState()
    }

    private func triggerBargeIn() {
        if ttsBusy || ttsPlaying || !ttsQueue.isEmpty || activeTtsTurn > 0 || playing {
            abortTtsRequest()
            if playing || state == .speaking { onInterrupted?() }
            playing = false
            updateState()
        }
    }

    // MARK: Supervisor bridge + Local TTS (Kokoro-82M)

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

    private func flushBridgedHeard() {
        cancelBridgedFlush()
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
        speechSynthesizer?.cancel()
    }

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
        let clean = ttsQueue.removeFirst().trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty {
            pumpTtsQueue()
            return
        }
        if speechSynthesizer == nil {
            speechSynthesizer = makeSpeechSynthesizer()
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
    }

    // MARK: State & Transcript

    private func onQueue(_ block: @escaping (VoiceSession) -> Void) {
        if let queue {
            queue.async { [weak self] in if let self { block(self) } }
        } else {
            block(self)
        }
    }

    private func updateState() {
        guard configuration != nil else { return }
        guard localSttActive || !voiceOn else {
            setState(.off)
            return
        }
        if !ready {
            setState(.connecting)
        } else if playing || ttsPlaying {
            setState(.speaking)
        } else if bridgedWaiting > 0 || ttsBusy || !ttsQueue.isEmpty {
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
