import CrewKit
import Foundation
import Observation

/// The voice supervisor, for SwiftUI: one spoken conversation about every
/// agent on every computer (share/voice/SPEC.md). It joins CrewKit's
/// VoiceSession to the phone's audio and to the app's computers.
@MainActor
@Observable
final class VoiceModel {
    private(set) var state: VoiceState = .off
    private(set) var transcript: [VoiceLine] = []
    private(set) var voiceOn = false
    private(set) var muted = false
    private(set) var hasKey = GeminiKey.load() != nil
    /// One line about the plumbing: what the microphone gives, how loud,
    /// what went to Gemini and what came back. Shown small under the bar.
    private(set) var diagnostics = ""
    var showingTranscript = false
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

    init(app: AppModel, config: ConfigModel) {
        self.app = app
        self.config = config
        stream = StreamModel(app: app, config: config)
        source = AppAgents(app: app, config: config)
        session = VoiceSession(tools: VoiceTools(source: source),
                               textClient: GeminiTextClient(url: GeminiLive.textURL),
                               ttsClient: GeminiTextClient(url: GeminiLive.ttsURL)) { key in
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
        // The conversation is the stream's: said here, it goes there; said
        // on any device, it comes back.
        session.onLine = { [weak self] line in
            MainActor.assumeIsolated { self?.stream.post(line) }
        }
        session.useSupervisorBridge = { [weak self] in
            MainActor.assumeIsolated { self?.stream.primarySupportsSupervisor ?? false }
        }
        session.onAskSupervisorStreaming = { [weak self] message, update in
            MainActor.assumeIsolated {
                guard let self else { update("Supervisor isn't available.", true); return }
                self.stream.askSupervisor(
                    message,
                    progress: { update($0, false) },
                    reply: { update($0, true) })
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

    /// Turns microphone and spoken replies on or off without ending the
    /// ongoing conversation.
    func setVoiceOn(_ on: Bool) {
        if on {
            guard !starting, !(voiceOn && session.isOn) else { return }
            guard GeminiKey.load() != nil else {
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
            audio.stop()
            voiceOn = false
            muted = false
            session.setMuted(false)
            session.setVoiceOn(false)
        }
    }

    @discardableResult
    private func startSession(voiceOn: Bool) -> Bool {
        guard let key = GeminiKey.load() else {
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

    /// Opens Voice settings, closing the transcript first if it's open
    /// (one sheet at a time).
    func openSettings() {
        guard showingTranscript else {
            showingSettings = true
            return
        }
        showingTranscript = false
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            showingSettings = true
        }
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
