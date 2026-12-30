import CrewKit
import Foundation
import Observation

/// Where live voice chat is routed: either the global Supervisor or a specific
/// agent session.
enum VoiceTarget: Equatable {
    case supervisor
    case agent(AgentRef)
}

/// The voice engine for SwiftUI: supports live voice chat with either the
/// Supervisor (share/voice/SPEC.md) or directly with any individual agent
/// session via on-device TinyASR STT + on-device Kokoro-82M TTS.
@MainActor
@Observable
final class VoiceModel {
    private(set) var state: VoiceState = .off
    private(set) var transcript: [VoiceLine] = []
    private(set) var voiceOn = false
    private(set) var muted = false
    private(set) var hasKey = GeminiKey.load() != nil
    private(set) var voiceTarget: VoiceTarget = .supervisor
    private(set) var lastAgentHeard = ""
    private(set) var lastAgentReply = ""
    /// One line about the plumbing: what the microphone gives, how loud,
    /// what went to Gemini and what came back. Shown small under the bar.
    private(set) var diagnostics = ""
    var showingSettings = false
    /// The Supervisor's stream, kept on the primary computer.
    let stream: StreamModel

    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private let config: ConfigModel
    @ObservationIgnored private let source: AppAgents
    @ObservationIgnored private let session: VoiceSession
    @ObservationIgnored private let audio = VoiceAudio()
    @ObservationIgnored private var ticker: Timer?
    @ObservationIgnored private var starting = false
    @ObservationIgnored private var agentReplyTask: Task<Void, Never>?
    @ObservationIgnored private var agentReplyFinish: (() -> Void)?

    init(app: AppModel, config: ConfigModel) {
        self.app = app
        self.config = config
        stream = StreamModel(app: app, config: config)
        source = AppAgents(app: app, config: config)
        session = VoiceSession(tools: VoiceTools(source: source),
                               textClient: GeminiTextClient(url: GeminiLive.textURL),
                               ttsClient: GeminiTextClient(url: GeminiLive.ttsURL),
                               makeSpeechRecognizer: { TinyAsrRecognizer() },
                               makeSpeechSynthesizer: { KokoroSynthesizer() }) { key in
            GeminiSocket(apiKey: key)
        }

        session.onState = { [weak self] state in
            MainActor.assumeIsolated { self?.stateChanged(state) }
        }
        session.onTranscript = { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.transcript = self.session.transcript
            }
        }
        // Only Supervisor turns go into the shared Supervisor stream; direct
        // session voice chats live in that session's own transcript.
        session.onLine = { [weak self] line in
            MainActor.assumeIsolated {
                guard let self, self.voiceTarget == .supervisor else { return }
                self.stream.post(line)
            }
        }
        session.useSupervisorBridge = { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return false }
                switch self.voiceTarget {
                case .supervisor:
                    return self.stream.primarySupportsSupervisor
                case .agent:
                    return true
                }
            }
        }
        session.onAskSupervisorStreaming = { [weak self] message, update in
            MainActor.assumeIsolated {
                guard let self else { update("Voice isn't available.", true); return }
                switch self.voiceTarget {
                case .supervisor:
                    self.stream.askSupervisor(
                        message,
                        progress: { update($0, false) },
                        reply: { update($0, true) })
                case .agent(let ref):
                    self.askAgent(ref: ref, message: message, update: update)
                }
            }
        }
        stream.onChange = { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.session.adoptTranscript(self.stream.entries)
            }
        }
        session.adoptTranscript(stream.entries)
        session.onAudio = { [weak self] pcm in
            MainActor.assumeIsolated { self?.audio.play(pcm) }
        }
        session.onInterrupted = { [weak self] in
            MainActor.assumeIsolated { self?.audio.flush() }
        }
        audio.onChunk = { [weak self] pcm in
            MainActor.assumeIsolated { self?.session.sendAudio(pcm) }
        }
        audio.onSpeech = { [weak self] in
            MainActor.assumeIsolated { self?.session.heardSpeech() }
        }
        audio.onPlaying = { [weak self] playing in
            MainActor.assumeIsolated { self?.session.playbackChanged(playing: playing) }
        }
        audio.onInterrupted = { [weak self] began in
            MainActor.assumeIsolated { self?.session.setPaused(began) }
        }
        audio.onProblem = { [weak self] problem in
            MainActor.assumeIsolated { self?.state = .error(problem) }
        }
        app.onAgentsChanged = { [weak self] in
            MainActor.assumeIsolated {
                self?.session.agentsChanged()
                self?.stream.checkPrimary()
            }
        }
        app.onScreenChanged = { [weak self] id in
            MainActor.assumeIsolated { self?.session.screenChanged(id) }
        }
        app.onFocusChanged = { [weak self] in
            MainActor.assumeIsolated { self?.session.focusChanged() }
        }
    }

    var isOn: Bool { session.isOn }

    func isVoiceActive(for target: VoiceTarget) -> Bool {
        voiceOn && voiceTarget == target
    }

    var activeTargetName: String {
        switch voiceTarget {
        case .supervisor:
            return "Supervisor"
        case .agent(let ref):
            return app.host(ref.computer)?.agent(ref.agent)?.name ?? "Session"
        }
    }

    func startVoice(for target: VoiceTarget) {
        let targetChanged = voiceTarget != target
        if targetChanged {
            cancelAgentReply()
            let wasBridged = (voiceTarget == .supervisor) ? stream.primarySupportsSupervisor : true
            let willBeBridged = (target == .supervisor) ? stream.primarySupportsSupervisor : true
            voiceTarget = target
            if case .agent = target {
                lastAgentHeard = ""
                lastAgentReply = ""
            }
            if voiceOn && wasBridged != willBeBridged {
                setVoiceOn(false)
            }
        }
        if case .agent(let ref) = target {
            app.host(ref.computer)?.watchTranscript(ref.agent)
        }
        if !voiceOn {
            setVoiceOn(true)
        }
    }

    func stopVoice(for target: VoiceTarget) {
        guard voiceTarget == target else { return }
        cancelAgentReply()
        setVoiceOn(false)
    }

    func toggleVoice(for target: VoiceTarget) {
        if isVoiceActive(for: target) {
            stopVoice(for: target)
        } else {
            startVoice(for: target)
        }
    }

    func navigateToActiveVoiceTarget() {
        switch voiceTarget {
        case .supervisor:
            if !app.isViewingSupervisor {
                app.path = [.supervisor]
            }
        case .agent(let ref):
            if app.focusedAgent != ref {
                app.path = [.agent(ref)]
            }
        }
    }

    /// Keeps computer connections ready and activates typed-mode announcements
    /// while the Supervisor sheet is open.
    func warmUp() {
        app.connectAll()
        if !session.isOn, GeminiKey.load() != nil {
            _ = startSession(voiceOn: false)
        }
        session.setPanelOpen(true)
    }

    func panelClosed() {
        session.setPanelOpen(false)
    }

    /// Current agents across all computers, for `@mention` suggestions.
    var agents: [VoiceAgent] { source.voiceAgents }

    /// An error that ended the session (as opposed to one it's recovering
    /// from).
    private var isStoppedError: Bool {
        if case .error = state { return !session.isOn }
        return false
    }

    // MARK: Starting, stopping, and typing

    func toggle() {
        setVoiceOn(!voiceOn)
    }

    func start() {
        setVoiceOn(true)
    }

    /// Sends a typed message to the Supervisor. When the primary computer runs
    /// the headless Supervisor, posts straight to the shared stream with no
    /// Gemini API key needed; otherwise falls back to the legacy Gemini session.
    func send(_ typed: String) {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if !voiceOn && stream.primarySupportsSupervisor {
            let expanded = VoiceSession.withMentions(text, agents: source.voiceAgents)
            stream.askSupervisor(expanded)
            return
        }
        if !session.isOn {
            guard startSession(voiceOn: false) else { return }
        }
        session.sendText(text)
    }

    /// Uploads images and/or videos to the primary Supervisor host and posts a
    /// user turn referencing them on the shared stream.
    func send(
        _ typed: String,
        images: [PendingImageAttachment],
        onProgress: (@MainActor (String) -> Void)? = nil
    ) async throws {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !images.isEmpty else { return }
        if images.isEmpty {
            send(typed)
            return
        }
        guard stream.primarySupportsSupervisor else {
            throw HostModel.ImageUploadError(message: "Connect to \(stream.computerName) to send media to the Supervisor.")
        }
        var uploaded: [(path: String, mime: String)] = []
        for (index, item) in images.enumerated() {
            let noun = item.isVideo ? "video" : "image"
            let baseLabel = images.count > 1
                ? "Uploading \(noun) \(index + 1) of \(images.count)"
                : "Uploading \(noun)"
            onProgress?("\(baseLabel)…")
            let path = try await stream.uploadSupervisorMedia(item) { frac in
                guard item.isVideo else { return }
                let pct = Int((frac * 100).rounded())
                onProgress?("\(baseLabel)… \(pct)%")
            }
            UploadedImageCache.shared.store(item.thumbnail, forRemotePath: path)
            if item.isVideo, let localURL = item.fileURL {
                UploadedImageCache.shared.storeVideo(from: localURL, forRemotePath: path)
            }
            uploaded.append((path: path, mime: item.mime))
        }
        let expanded = text.isEmpty ? "" : VoiceSession.withMentions(text, agents: source.voiceAgents)
        stream.askSupervisor(expanded, images: uploaded)
    }

    private var canUseLocalStt: Bool {
        switch voiceTarget {
        case .supervisor:
            return stream.primarySupportsSupervisor
        case .agent:
            return true
        }
    }

    /// Turns microphone and spoken replies on or off without ending the
    /// ongoing conversation.
    func setVoiceOn(_ on: Bool) {
        if on {
            guard !starting, !(voiceOn && session.isOn) else { return }
            if !canUseLocalStt && GeminiKey.load() == nil {
                hasKey = false
                state = .error("Add your Gemini API key to talk to your agents.")
                openSettings()
                return
            }
            starting = true
            Task {
                defer { starting = false }
                guard await VoiceAudio.requestMicrophone() else {
                    state = .error("Crew can't use the microphone. Allow it in Settings → Privacy & Security → Microphone.")
                    return
                }
                do {
                    try audio.start()
                } catch {
                    state = .error("The audio couldn't start: \(error.localizedDescription)")
                    return
                }
                // Keep connections to the computers while talking, even locked.
                app.connectAll()
                voiceOn = true
                if session.isOn {
                    session.setVoiceOn(true)
                } else if !startSession(voiceOn: true) {
                    audio.stop()
                    voiceOn = false
                }
            }
        } else {
            cancelAgentReply()
            audio.stop()
            voiceOn = false
            muted = false
            session.setMuted(false)
            session.setVoiceOn(false)
        }
    }

    @discardableResult
    private func startSession(voiceOn: Bool) -> Bool {
        let key = GeminiKey.load() ?? ""
        if key.isEmpty && !(voiceOn && canUseLocalStt) {
            hasKey = false
            state = .error("Add your Gemini API key in Settings.")
            openSettings()
            return false
        }
        app.connectAll()
        session.start(.init(apiKey: key, voice: config.voiceName, prompt: Self.prompt, declarations: Self.declarations,
                            language: config.voiceLanguage.isEmpty ? nil : config.voiceLanguage),
                      voiceOn: voiceOn)
        ticker?.invalidate()
        ticker = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.session.tick()
                if self.voiceOn {
                    self.audio.check()
                    self.updateDiagnostics()
                }
            }
        }
        return true
    }

    func stop() {
        cancelAgentReply()
        ticker?.invalidate()
        ticker = nil
        session.stop()
        audio.stop()
        voiceOn = false
        muted = false
        session.setMuted(false)
        state = .off
    }

    private func updateDiagnostics() {
        let bars = min(5, Int((audio.level * 100).squareRoot() * 1.2))
        let meter = String(repeating: "▮", count: bars) + String(repeating: "▯", count: 5 - bars)
        var line = "mic \(audio.inputDescription) \(meter) · sent \(session.audioSent) · got \(session.messagesReceived) · heard \(session.heardPieces)"
        if audio.restarts > 0 { line += " · restarts \(audio.restarts)" }
        diagnostics = line
    }

    func toggleMute() {
        muted.toggle()
        session.setMuted(muted)
    }

    private func stateChanged(_ new: VoiceState) {
        state = new
        // A recording in place of the mic waits while the supervisor
        // speaks or a reply is on its way (there's no barge-in from a file).
        audio.holdFile = new == .speaking || new == .thinking
        // A problem that ended the session: let the audio go.
        if case .error = new, !session.isOn {
            ticker?.invalidate()
            ticker = nil
            audio.stop()
            voiceOn = false
        }
    }

    /// Clears the history for every device, on the computer that keeps it.
    func clearTranscript() {
        stream.clear()
        session.clearTranscript()
    }

    /// Opens Voice settings.
    func openSettings() {
        showingSettings = true
    }

    // MARK: Direct Agent Session Voice Bridge

    private func cancelAgentReply() {
        agentReplyTask?.cancel()
        agentReplyTask = nil
        let finish = agentReplyFinish
        agentReplyFinish = nil
        finish?()
    }

    private func askAgent(ref: AgentRef, message: String, update: @escaping (String, Bool) -> Void) {
        cancelAgentReply()
        guard let host = app.host(ref.computer), host.state == .connected else {
            update("That computer isn't connected right now.", true)
            return
        }
        guard host.agent(ref.agent) != nil else {
            update("That session is no longer open.", true)
            return
        }

        lastAgentHeard = message
        lastAgentReply = ""

        host.watchTranscript(ref.agent)
        let baselineItems = host.transcript(ref.agent).items
        let baselineLastID = baselineItems.last?.id
        let baselineCount = baselineItems.count

        host.startIfNeeded(ref.agent)
        host.say(ref.agent, message)

        var completed = false
        let emitFinal: (String) -> Void = { [weak self] text in
            guard !completed else { return }
            completed = true
            self?.agentReplyFinish = nil
            self?.agentReplyTask = nil
            update(text, true)
        }
        agentReplyFinish = {
            guard !completed else { return }
            completed = true
            update("", true)
        }

        agentReplyTask = Task { [weak self] in
            let deadline = Date().addingTimeInterval(180)
            var sawWorking = false
            var lastRawAssistant = ""
            var lastSpokenStreamed = ""
            var quietSince: Date?

            while !Task.isCancelled && Date() < deadline {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self else { return }
                guard let currentHost = self.app.host(ref.computer), currentHost.state == .connected else {
                    emitFinal("Lost the connection to that computer.")
                    return
                }
                guard let currentAgent = currentHost.agent(ref.agent) else {
                    emitFinal("That session was closed.")
                    return
                }

                let phase = currentAgent.phase
                if phase == .working {
                    sawWorking = true
                    quietSince = nil
                }

                // Surface blocking prompts/approvals immediately by voice.
                if currentAgent.needsYou {
                    let reqQuestion = currentAgent.observation["request"]["question"].string ?? ""
                    let prompt = !reqQuestion.isEmpty ? reqQuestion
                        : (!currentAgent.message.isEmpty ? currentAgent.message : "\(currentAgent.name) needs your approval.")
                    self.lastAgentReply = prompt
                    emitFinal(Self.spokenText(from: prompt))
                    return
                }

                if phase == .failed {
                    let err = currentAgent.error.isEmpty ? "The session stopped with an error." : currentAgent.error
                    self.lastAgentReply = err
                    emitFinal(Self.spokenText(from: err))
                    return
                }

                // Read structured transcript delta when supported.
                if currentHost.supportsTranscript {
                    let items = currentHost.transcript(ref.agent).items
                    let newItems: ArraySlice<TranscriptItem>
                    if let baselineLastID, let idx = items.lastIndex(where: { $0.id == baselineLastID }) {
                        newItems = items[(idx + 1)...]
                    } else if items.count > baselineCount {
                        newItems = items[baselineCount...]
                    } else {
                        newItems = []
                    }

                    // Prefer assistant text after the newly echoed user message, or any new assistant item.
                    let searchSlice: ArraySlice<TranscriptItem>
                    if let userIdx = newItems.lastIndex(where: { $0.kind == .user }) {
                        searchSlice = newItems[(userIdx + 1)...]
                    } else {
                        searchSlice = newItems
                    }

                    let assistantParts = searchSlice
                        .filter { $0.kind == .assistant && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                        .map(\.text)

                    if !assistantParts.isEmpty {
                        sawWorking = true
                        let combined = assistantParts.joined(separator: "\n\n")
                        if combined != lastRawAssistant {
                            lastRawAssistant = combined
                            self.lastAgentReply = combined
                            quietSince = Date()
                            let spoken = Self.spokenText(from: combined)
                            if phase == .working && !spoken.isEmpty && spoken != lastSpokenStreamed {
                                lastSpokenStreamed = spoken
                                update(spoken, false)
                            }
                        }
                    }

                    if sawWorking && phase != .working {
                        if !lastRawAssistant.isEmpty {
                            // Brief settle so crewd's 400ms transcript poll flushes the final line.
                            if let q = quietSince, Date().timeIntervalSince(q) >= 0.55 {
                                let finalSpoken = Self.spokenText(from: lastRawAssistant)
                                emitFinal(finalSpoken.isEmpty ? "Done." : finalSpoken)
                                return
                            }
                            if quietSince == nil { quietSince = Date() }
                        } else {
                            if quietSince == nil { quietSince = Date() }
                            if let q = quietSince, Date().timeIntervalSince(q) >= 1.2 {
                                emitFinal("\(currentAgent.name) finished.")
                                return
                            }
                        }
                    }
                } else if sawWorking && phase != .working {
                    if let screenLines = await currentHost.readScreen(ref.agent) {
                        let tail = screenLines
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                            .suffix(4)
                            .joined(separator: " ")
                        self.lastAgentReply = tail
                        emitFinal(tail.isEmpty ? "\(currentAgent.name) finished." : Self.spokenText(from: tail))
                        return
                    }
                    emitFinal("\(currentAgent.name) finished.")
                    return
                }
            }

            if !Task.isCancelled {
                emitFinal("")
            }
        }
    }

    /// Strips fenced code blocks and heavy markdown syntax so TTS reads agent
    /// replies naturally while the full markdown stays visible in Chat.
    static func spokenText(from raw: String) -> String {
        var text = raw
        // Replace fenced code blocks with a brief cue.
        if let fenceRegex = try? NSRegularExpression(pattern: "```[\\s\\S]*?```", options: []) {
            let range = NSRange(text.startIndex..., in: text)
            text = fenceRegex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: " (code block in chat) ")
        }
        // Replace Markdown links [label](url) with label.
        if let linkRegex = try? NSRegularExpression(pattern: "\\[([^\\]]+)\\]\\([^)]+\\)", options: []) {
            let range = NSRange(text.startIndex..., in: text)
            text = linkRegex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "$1")
        }
        // Remove inline formatting symbols and heading hashes.
        let cleanedLines = text.components(separatedBy: .newlines).map { line -> String in
            var l = line.trimmingCharacters(in: .whitespaces)
            while l.hasPrefix("#") { l.removeFirst() }
            if l.hasPrefix("- ") || l.hasPrefix("* ") { l = String(l.dropFirst(2)) }
            l = l.replacingOccurrences(of: "**", with: "")
                 .replacingOccurrences(of: "__", with: "")
                 .replacingOccurrences(of: "`", with: "")
            return l.trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }

        let joined = cleanedLines.joined(separator: "\n")
        if joined.count > 1600 {
            return String(joined.prefix(1600)) + "…"
        }
        return joined
    }

    // MARK: The key

    func saveKey(_ key: String) -> Bool {
        let saved = GeminiKey.save(key)
        hasKey = GeminiKey.load() != nil
        if saved, case .error = state, !session.isOn { state = .off }
        return saved
    }

    func removeKey() {
        stop()
        GeminiKey.delete()
        hasKey = false
    }

    var keyHint: String? { GeminiKey.load().map(GeminiKey.hint) }

    /// The tools, read from share/voice/SPEC.md, bundled with the app, as
    /// the desktop reads them; nil falls back to CrewKit's copy (the same
    /// text, which a test checks).
    static let declarations: JSON? = {
        guard let url = Bundle.main.url(forResource: "SPEC", withExtension: "md"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return GeminiLive.declarations(fromSpec: text)
    }()

    /// share/voice/prompt.md, bundled with the app.
    static let prompt: String = {
        guard let url = Bundle.main.url(forResource: "prompt", withExtension: "md"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return "You are Crew's voice supervisor. Use the tools for anything about the agents."
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }()
}

/// Every agent on every computer, for the supervisor's tools. An agent's id
/// here is `<computer id>/<agent id>`.
final class AppAgents: VoiceAgentSource {
    private weak var app: AppModel?
    private weak var configModel: ConfigModel?

    init(app: AppModel, config: ConfigModel) {
        self.app = app
        self.configModel = config
    }

    private func find(_ id: String) -> (HostModel, String)? {
        MainActor.assumeIsolated {
            guard let app, let slash = id.firstIndex(of: "/"),
                  let host = app.host(String(id[..<slash])) else { return nil }
            return (host, String(id[id.index(after: slash)...]))
        }
    }

    var voiceAgents: [VoiceAgent] {
        MainActor.assumeIsolated {
            guard let app else { return [] }
            return app.orderedHosts.flatMap { host -> [VoiceAgent] in
                let reachable = host.state == .connected
                let tellsWaiting = Self.tellsWaiting(host.connection.welcome?.crewdVersion ?? "")
                return host.agents.map { agent in
                    let screenTail: String
                    if let screen = host.connection.screens[agent.id], screen.hasContent {
                        let tail = VoiceTools.lastLines(
                            (screen.scrollback + screen.screen).suffix(120).map(Rows.text), 8
                        )
                        screenTail = tail.count > 600 ? String(tail.suffix(600)) : tail
                    } else {
                        screenTail = ""
                    }
                    return VoiceAgent(id: "\(host.computer.id)/\(agent.id)", name: agent.name,
                                      agent: agent.agentName, folder: host.displayPath(agent.directory), computer: host.name,
                                      state: VoiceAgent.state(of: agent, reachable: reachable),
                                      question: agent.message, kind: agent.kind, failed: agent.failed,
                                      tellsWaiting: tellsWaiting, observation: agent.observation, screenTail: screenTail)
                }
            }
        }
    }

    /// crewd 0.4 and later say when an agent is waiting.
    static func tellsWaiting(_ version: String) -> Bool {
        let parts = version.split(separator: ".").compactMap { Int($0) }
        guard parts.count >= 2 else { return false }
        return parts[0] > 0 || parts[1] >= 4
    }

    var focusedAgent: String? {
        MainActor.assumeIsolated {
            guard let ref = app?.focusedAgent else { return nil }
            return "\(ref.computer)/\(ref.agent)"
        }
    }

    func readScreen(_ id: String, completion: @escaping ([String]?) -> Void) {
        guard let found = find(id) else { return completion(nil) }
        let (host, agent) = found
        Task { @MainActor in
            completion(await host.readScreen(agent))
        }
    }

    func type(_ id: String, _ text: String) {
        guard let found = find(id) else { return }
        let (host, agent) = found
        MainActor.assumeIsolated {
            // The text as a paste (crewd brackets it when the terminal has
            // bracketed paste on), then Enter on its own, 100 ms later, as
            // the desktop does: some agents take an Enter inside a paste as
            // a new line.
            host.connection.paste(agent, text)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                MainActor.assumeIsolated {
                    if let current = host.agent(agent), current.running && !current.needsYou {
                        host.key(agent, .enter)
                    }
                }
            }
        }
    }

    func submit(_ id: String, request: String, choice: String, completion: @escaping (Bool) -> Void) {
        guard let (host, agent) = find(id) else { return completion(false) }
        MainActor.assumeIsolated {
            host.connection.answer(agent, requestID: request, choice: choice, completion: completion)
        }
    }

    func press(_ id: String, _ input: AnswerInput) {
        guard let found = find(id) else { return }
        let (host, agent) = found
        MainActor.assumeIsolated {
            switch input {
            case .characters(let text):
                for scalar in text.unicodeScalars { host.character(agent, scalar) }
            case .enter:
                host.key(agent, .enter)
            case .escape:
                host.key(agent, .escape)
            }
        }
    }

    func focus(_ id: String) {
        guard let found = find(id) else { return }
        let (host, agent) = found
        MainActor.assumeIsolated {
            app?.path = [.agent(AgentRef(computer: host.computer.id, agent: agent))]
        }
    }

    func close(_ id: String) {
        guard let found = find(id) else { return }
        let (host, agent) = found
        MainActor.assumeIsolated {
            host.close(agent)
            if app?.focusedAgent?.agent == agent { app?.path = [] }
        }
    }

    var voiceComputers: [VoiceComputer] {
        MainActor.assumeIsolated {
            guard let app else { return [] }
            return app.orderedHosts.map { host in
                VoiceComputer(id: host.computer.id, name: host.name, connected: host.state == .connected,
                              recent: host.recent.map(host.displayPath))
            }
        }
    }

    func createAgent(computerId: String, agent: String, folder: String, name: String, skipPermissions: Bool,
                     completion: @escaping (VoiceCreateResult) -> Void) {
        Task { @MainActor in
            guard let app, let host = app.host(computerId) else {
                completion(.failed("That computer isn't connected."))
                return
            }
            let result = await host.create(agent: agent, directory: folder, name: name, skipPermissions: skipPermissions)
            switch result {
            case .success(let id):
                let created = host.agents.first(where: { $0.id == id })?.name
                    ?? (name.isEmpty ? NameMatcher.basename(folder.isEmpty ? "~" : folder) : name)
                completion(.created(created))
            case .failure(let problem):
                completion(.failed(problem.message))
            }
        }
    }

    func config(action: String, target: String, key: String, value: JSON) -> JSON {
        MainActor.assumeIsolated {
            configModel?.handleRequest(action: action, target: target, key: key, value: value)
                ?? ["ok": false, "error": "config isn't available"]
        }
    }

    func notifyUser(title: String, message: String, target: String) -> JSON {
        MainActor.assumeIsolated {
            PushModel.shared.sendFromSupervisor(title: title, message: message, target: target)
        }
    }
}
