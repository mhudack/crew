import Foundation

/// A computer as the voice supervisor sees it.
public struct VoiceComputer: Equatable, Sendable {
    public var id: String
    public var name: String
    public var connected: Bool
    public var recent: [String]

    public init(id: String, name: String, connected: Bool, recent: [String] = []) {
        self.id = id
        self.name = name
        self.connected = connected
        self.recent = recent
    }
}

/// An agent as the voice supervisor sees it, on any computer.
public struct VoiceAgent: Equatable, Sendable {
    /// SPEC.md's states, as list_agents says them.
    public enum State: String, Sendable {
        case needsYou = "needs you"
        case working
        case done
        case idle
        case notStarted = "not started"
        case exited
        case unreachable
    }

    /// Unique across computers.
    public var id: String
    public var name: String
    /// "Claude Code", "Codex" or "agy".
    public var agent: String
    /// As shown, with `~`.
    public var folder: String
    public var computer: String
    public var state: State
    /// State evidence and the current prompt, if crewd recognized it.
    public var observation: JSON
    /// What it's asking, when it needs you; "" when it hasn't said.
    public var question: String
    /// Why it's blocked: "permission", "question", "auth", or "".
    public var kind: String
    /// Its last report was an error.
    public var failed: Bool
    /// Its crewd says when an agent is waiting (crewd 0.4 and later). With
    /// an older one, prompt replies require manual review.
    public var tellsWaiting: Bool
    /// Short tail of an already-attached terminal screen (sync, zero RPC).
    public var screenTail: String

    public init(id: String, name: String, agent: String, folder: String, computer: String, state: State,
                question: String = "", kind: String = "", failed: Bool = false, tellsWaiting: Bool = true,
                observation: JSON = .null, screenTail: String = "") {
        self.id = id
        self.name = name
        self.agent = agent
        self.folder = folder
        self.computer = computer
        self.state = state
        self.observation = observation
        self.question = question
        self.kind = kind
        self.failed = failed
        self.tellsWaiting = tellsWaiting
        self.screenTail = screenTail
    }

    /// The state of a crewd agent, from its phase (as the window works it
    /// out), on a computer that is or isn't connected.
    public static func state(of agent: Agent, reachable: Bool) -> State {
        guard reachable else { return .unreachable }
        switch agent.phase {
        case .notStarted: return .notStarted
        case .failed: return agent.running ? .done : .exited
        case .stopped: return .exited
        case .blocked: return .needsYou
        case .working: return .working
        case .unread: return .done
        case .idle: return agent.activity == "done" ? .done : .idle
        }
    }

    /// The question in words, for list_agents, read and announcements.
    public var questionText: String {
        if !question.isEmpty { return question }
        switch kind {
        case "permission": return "it's asking for permission"
        case "question": return "it has a question"
        case "auth": return "it needs you to sign in"
        default: return ""
        }
    }

    public var isRunning: Bool { ![.notStarted, .exited, .unreachable].contains(state) }
}

/// What answering a prompt types.
public enum AnswerInput: Equatable, Sendable {
    case characters(String)
    case enter
    case escape
}

/// Outcome of creating an agent via the supervisor.
public enum VoiceCreateResult: Equatable, Sendable {
    case created(String)
    case failed(String)
}

/// What the supervisor's tools act on: every agent on every computer. The
/// app implements it over its connections; tests, over a fake.
public protocol VoiceAgentSource: AnyObject {
    var voiceAgents: [VoiceAgent] { get }
    /// The agent on screen, which "it" refers to.
    var focusedAgent: String? { get }
    /// The visible screen, top to bottom, one string per row; nil if it
    /// can't be had.
    func readScreen(_ id: String, completion: @escaping ([String]?) -> Void)
    /// Types `text` as a paste (bracketed when the terminal wants that),
    /// then Enter as a separate write.
    func type(_ id: String, _ text: String)
    func press(_ id: String, _ input: AnswerInput)
    func submit(_ id: String, request: String, choice: String, completion: @escaping (Bool) -> Void)
    func focus(_ id: String)
    /// Stops it and takes it off the list.
    func close(_ id: String)
    /// Computers Crew knows about, with their recent folders.
    var voiceComputers: [VoiceComputer] { get }
    /// Starts a new agent on a computer.
    func createAgent(computerId: String, agent: String, folder: String, name: String, skipPermissions: Bool,
                     completion: @escaping (VoiceCreateResult) -> Void)
    /// Reads or updates Crew configuration (desktop or ios).
    func config(action: String, target: String, key: String, value: JSON) -> JSON
    /// Sends a push notification to desktop and/or phone.
    func notifyUser(title: String, message: String, target: String) -> JSON
}

public extension VoiceAgentSource {
    var voiceComputers: [VoiceComputer] { [] }
    func createAgent(computerId: String, agent: String, folder: String, name: String, skipPermissions: Bool,
                     completion: @escaping (VoiceCreateResult) -> Void) {
        completion(.failed("creating agents isn't available"))
    }
    func config(action: String, target: String, key: String, value: JSON) -> JSON {
        ["ok": false, "error": "config isn't available"]
    }
    func notifyUser(title: String, message: String, target: String) -> JSON {
        ["ok": false, "error": "notifications aren't available"]
    }
}

/// Something to tell the person, unasked.
public struct Announcement: Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        case needsYou
        case done
    }

    public var id: String
    public var reason: Reason
    /// One line, without the `[crew] ` in front.
    public var text: String
}

/// The five tools (SPEC.md "Tools"), and the watching of agents that
/// announcements and `answer` need.
public final class VoiceTools {
    public weak var source: VoiceAgentSource?
    private let now: () -> Date

    private var states: [String: VoiceAgent] = [:]
    /// The agent that most recently started needing the person.
    public private(set) var lastAsked: String?
    /// The agent the last `say` or `answer` went to.
    public private(set) var lastActedOn: String?
    /// When the person last told each agent something, by id.
    private var acted: [String: Date] = [:]

    /// What one of the tools did, for the transcript: one line.
    public var onAction: ((String) -> Void)?
    /// Called with an agent's id after `say` or `answer` acted on it.
    public var onActed: ((String) -> Void)?

    public init(source: VoiceAgentSource?, now: @escaping () -> Date = Date.init) {
        self.source = source
        self.now = now
    }

    private var agents: [VoiceAgent] { source?.voiceAgents ?? [] }

    // MARK: Names

    /// What to call an agent out loud: its name, and its computer when
    /// another has the same name.
    public func spokenName(_ agent: VoiceAgent, among all: [VoiceAgent]? = nil) -> String {
        let all = all ?? agents
        let same = all.filter { $0.name.lowercased() == agent.name.lowercased() }
        return same.count > 1 ? "\(agent.name) on \(agent.computer)" : agent.name
    }

    /// The roster appended to the system instruction.
    public func roster() -> String {
        let all = agents
        guard !all.isEmpty else { return "There are no agents right now." }
        let focused = source?.focusedAgent
        let parts = all.map { agent -> String in
            var part = "\(agent.name) (\(agent.agent), \(agent.folder), on \(agent.computer)): \(agent.state.rawValue)"
            if agent.state == .needsYou, !agent.questionText.isEmpty {
                part += ": \"\(agent.questionText)\""
            }
            if agent.id == focused { part += " (on screen)" }
            return part
        }
        return "Agents right now: " + parts.joined(separator: "; ")
    }

    /// Words speech recognition should expect: "crew", agent names, folder
    /// names and computer names; at most 100.
    public func vocabulary() -> [String] {
        var words = ["crew"]
        for agent in agents {
            words += [agent.name, NameMatcher.basename(agent.folder), agent.computer]
        }
        var seen = Set<String>()
        return words.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }.prefix(100).map { $0 }
    }

    // MARK: Watching

    /// Takes in the agents' current states, and says what's worth
    /// announcing. The first call only learns them.
    public func update() -> [Announcement] {
        let all = agents
        var announcements: [Announcement] = []
        var next: [String: VoiceAgent] = [:]
        let time = now()
        for agent in all {
            next[agent.id] = agent
            guard let before = states[agent.id] else { continue }
            // The person just told it something: they know.
            let caused = acted[agent.id].map { time.timeIntervalSince($0) < 3 } ?? false
            if agent.state == .needsYou {
                let new = before.state != .needsYou && before.state != .unreachable
                let newQuestion = before.state == .needsYou && agent.question != before.question && !agent.question.isEmpty
                if new || newQuestion {
                    lastAsked = agent.id
                    if !caused {
                        let question = agent.questionText
                        let name = spokenName(agent, among: all)
                        announcements.append(Announcement(
                            id: agent.id, reason: .needsYou,
                            text: question.isEmpty ? "\(name) needs you" : "\(name) needs you: \(question)"))
                    }
                }
            } else if before.state == .working && agent.state == .done && !caused {
                let name = spokenName(agent, among: all)
                announcements.append(Announcement(
                    id: agent.id, reason: .done,
                    text: "\(name) is done"))
            }
        }
        states = next
        if let lastAsked, next[lastAsked]?.state != .needsYou { self.lastAsked = nil }
        return announcements
    }

    /// Whether an announcement still holds, by the time it can be said.
    public func stillTrue(_ announcement: Announcement) -> Bool {
        guard let agent = agents.first(where: { $0.id == announcement.id }) else { return false }
        switch announcement.reason {
        case .needsYou: return agent.state == .needsYou
        case .done: return agent.state == .done || agent.state == .idle
        }
    }

    // MARK: Running the tools

    public func run(_ name: String, _ args: JSON, completion: @escaping (JSON) -> Void) {
        switch name {
        case "list_agents": completion(listAgents())
        case "read": read(args, completion: completion)
        case "say": completion(say(args))
        case "answer": answer(args, completion: completion)
        case "focus": completion(focus(args))
        case "close": completion(close(args))
        case "create": create(args, completion: completion)
        case "config": completion(configTool(args))
        case "notify_user": completion(notifyUserTool(args))
        default: completion(["error": .string("there's no tool called \(name)")])
        }
    }

    private func listAgents() -> JSON {
        let all = agents
        let focused = source?.focusedAgent
        onAction?("Looked at the agents")
        var response: [String: JSON] = ["agents": .array(all.map { agent in
            var entry: [String: JSON] = [
                "name": .string(agent.name), "agent": .string(agent.agent), "folder": .string(agent.folder),
                "computer": .string(agent.computer), "state": .string(agent.state.rawValue),
                "focused": .bool(agent.id == focused),
            ]
            if agent.observation != .null { entry["observation"] = agent.observation }
            if agent.state == .needsYou, !agent.questionText.isEmpty { entry["question"] = .string(agent.questionText) }
            if !agent.screenTail.isEmpty { entry["screen_tail"] = .string(agent.screenTail) }
            return .object(entry)
        })]
        let computers = source?.voiceComputers ?? []
        if !computers.isEmpty {
            response["computers"] = .array(computers.map { comp in
                .object([
                    "name": .string(comp.name),
                    "connected": .bool(comp.connected),
                    "recent": JSON(comp.recent),
                ])
            })
        }
        return .object(response)
    }

    /// The agent a tool's `agent` argument means, or the error to give back.
    func resolve(_ spoken: String?) -> Result<VoiceAgent, Failure> {
        let all = agents
        let spoken = spoken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if spoken.isEmpty || ["it", "that one", "this one"].contains(spoken.lowercased()) {
            if let focused = source?.focusedAgent, let agent = all.first(where: { $0.id == focused }) {
                return .success(agent)
            }
            return .failure(Failure(["error": "which agent?", "agents": JSON(all.map { spokenName($0, among: all) })]))
        }
        let candidates = all.map { NameMatcher.Candidate(id: $0.id, name: $0.name, folder: $0.folder, computer: $0.computer) }
        switch NameMatcher.match(spoken, in: candidates) {
        case .agent(let id):
            return .success(all.first { $0.id == id }!)
        case .ambiguous(let ids):
            let names = ids.compactMap { id in all.first { $0.id == id } }.map { "\($0.name) on \($0.computer)" }
            return .failure(Failure(["error": "which one?", "candidates": JSON(names)]))
        case .none:
            return .failure(Failure(["error": .string("no agent called \(spoken)"),
                                     "agents": JSON(all.map { spokenName($0, among: all) })]))
        }
    }

    struct Failure: Error {
        var response: JSON
        init(_ response: JSON) { self.response = response }
    }

    private func unreachable(_ agent: VoiceAgent) -> JSON {
        ["error": .string("\(agent.computer) can't be reached right now")]
    }

    private func read(_ args: JSON, completion: @escaping (JSON) -> Void) {
        let agent: VoiceAgent
        switch resolve(args["agent"].string) {
        case .success(let found): agent = found
        case .failure(let failure): return completion(failure.response)
        }
        let count = max(1, min(120, args["lines"].int ?? 40))
        var response: [String: JSON] = ["name": .string(agent.name), "state": .string(agent.state.rawValue)]
        if agent.observation != .null { response["observation"] = agent.observation }
        if agent.state == .needsYou, !agent.questionText.isEmpty { response["question"] = .string(agent.questionText) }
        onAction?("Read \(agent.name)")
        switch agent.state {
        case .unreachable: return completion(unreachable(agent))
        case .notStarted:
            response["screen"] = ""
            return completion(.object(response))
        default: break
        }
        guard let source else { return completion(["error": "Crew isn't ready"]) }
        source.readScreen(agent.id) { lines in
            guard let lines else {
                return completion(["error": .string("couldn't read \(agent.name)'s screen")])
            }
            response["screen"] = .string(VoiceTools.lastLines(lines, count))
            completion(.object(response))
        }
    }

    /// The last `count` non-blank lines, right-trimmed.
    public static func lastLines(_ lines: [String], _ count: Int) -> String {
        let trimmed = lines.map { line -> String in
            var line = line
            while let last = line.last, last.isWhitespace { line.removeLast() }
            return line
        }.filter { !$0.isEmpty }
        return trimmed.suffix(count).joined(separator: "\n")
    }

    private func say(_ args: JSON) -> JSON {
        let agent: VoiceAgent
        switch resolve(args["agent"].string) {
        case .success(let found): agent = found
        case .failure(let failure): return failure.response
        }
        let text = (args["text"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return ["error": "nothing to say"] }
        if agent.state == .unreachable { return unreachable(agent) }
        guard agent.isRunning else { return ["error": .string("\(agent.name) isn't running")] }
        if agent.state == .needsYou { return ["error": "Use answer for a verified prompt, or open the terminal."] }
        if Destructive.isDestructive(text) && args["confirmed"].bool != true {
            onAction?("Asked before telling \(agent.name): \(text)")
            return ["needs_confirmation": true, "readback": .string("Tell \(spokenName(agent)): \(text)")]
        }
        acted[agent.id] = now()
        lastActedOn = agent.id
        source?.type(agent.id, text)
        onActed?(agent.id)
        onAction?("Told \(agent.name): \(text)")
        return ["ok": true]
    }

    /// How a risky prompt is read back: "Allow Bash(rm -rf build)?" as
    /// "auneme wants to run rm -rf build".
    static func readback(_ name: String, _ prompt: String) -> String {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let allow = try! NSRegularExpression(pattern: #"^(?:allow\s+)?([A-Za-z]+)\((.*)\)\s*\??$"#, options: [.caseInsensitive])
        if let match = allow.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let tool = Range(match.range(at: 1), in: text), let what = Range(match.range(at: 2), in: text) {
            let verb = text[tool].lowercased() == "bash" ? "run" : text[tool].lowercased()
            return "\(name) wants to \(verb) \(text[what])"
        }
        return "\(name) wants to \(text)"
    }

    private func answer(_ args: JSON, completion: @escaping (JSON) -> Void) {
        let all = agents
        let agent: VoiceAgent
        if let spoken = args["agent"].string, !spoken.trimmingCharacters(in: .whitespaces).isEmpty {
            switch resolve(spoken) {
            case .success(let found): agent = found
            case .failure(let failure): return completion(failure.response)
            }
        } else if let id = lastAsked, let found = all.first(where: { $0.id == id && $0.state == .needsYou }) {
            agent = found
        } else {
            // The first that needs you, in list order.
            if let first = all.first(where: { $0.state == .needsYou }) {
                agent = first
            } else if let focused = source?.focusedAgent, let found = all.first(where: { $0.id == focused }), !found.tellsWaiting {
                agent = found
            } else {
                return completion(["error": "nothing is waiting for an answer"])
            }
        }
        if agent.state == .unreachable { return completion(unreachable(agent)) }
        guard agent.state == .needsYou || (!agent.tellsWaiting && agent.isRunning) else {
            return completion(["error": "nothing is waiting for an answer"])
        }
        guard let request = args["request"].string, !request.isEmpty,
              request == agent.observation["request"]["id"].string else {
            return completion(["error": "Missing or stale request. Read the current prompt and ask again."])
        }
        let raw = (args["choice"].string ?? args["choice"].int.map(String.init) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let choice = raw == "y" ? "yes" : raw == "n" ? "no" : raw
        guard let source else { return completion(unreachable(agent)) }
        source.readScreen(agent.id) { [weak self] screen in
            guard let self, let source = self.source else { return }
            let bottom = (screen ?? []).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.suffix(12)
            if choice != "no", bottom.isEmpty {
                return completion(["error": "Could not read the prompt. Open the terminal."])
            }
            if choice != "no", args["confirmed"].bool != true {
                let risky = Destructive.isDestructive(agent.question) ? agent.question
                    : bottom.first(where: Destructive.isDestructive)
                if let risky {
                    self.onAction?("Asked before answering \(agent.name)")
                    return completion(["needs_confirmation": true,
                                       "readback": .string(VoiceTools.readback(self.spokenName(agent), risky))])
                }
            }
            source.submit(agent.id, request: request, choice: choice) { [weak self] ok in
                guard let self else { return }
                guard ok else {
                    return completion(["error": "Could not verify submission. Inspect the terminal before trying again."])
                }
                self.acted[agent.id] = self.now()
                self.lastActedOn = agent.id
                self.onActed?(agent.id)
                self.onAction?("Submitted answer to \(agent.name): \(choice)")
                completion(["ok": true])
            }
        }
    }

    /// Closing stops it, whatever it was doing: always read back first.
    private func close(_ args: JSON) -> JSON {
        switch resolve(args["agent"].string) {
        case .success(let agent):
            guard args["confirmed"].bool == true else {
                let readback = "Close \(agent.name) on \(agent.computer)? It stops the agent and takes it off the list."
                onAction?("Asked to confirm: \(readback)")
                return ["needs_confirmation": true, "readback": .string(readback)]
            }
            source?.close(agent.id)
            onAction?("Closed \(agent.name)")
            return ["ok": true]
        case .failure(let failure):
            return failure.response
        }
    }

    private func focus(_ args: JSON) -> JSON {
        switch resolve(args["agent"].string) {
        case .success(let agent):
            source?.focus(agent.id)
            onAction?("Showed \(agent.name)")
            return ["ok": true]
        case .failure(let failure):
            return failure.response
        }
    }

    private func configTool(_ args: JSON) -> JSON {
        guard let source else { return ["error": "Crew isn't ready"] }
        let action = (args["action"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let target = (args["target"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let key = (args["key"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawValue = args["value"]
        let value: JSON = rawValue.string.map(CrewConfig.parseCLIValue) ?? rawValue
        let res = source.config(action: action, target: target, key: key, value: value)
        guard res["ok"].bool == true else {
            return ["error": .string(res["error"].string ?? "config failed")]
        }
        if action == "set" {
            onAction?("Updated \(target) \(key)")
        } else {
            onAction?("Checked settings")
        }
        return res
    }

    private func create(_ args: JSON, completion: @escaping (JSON) -> Void) {
        let rawAgent = NameMatcher.normalize(args["agent"].string ?? "")
        let kind: String
        let label: String
        switch rawAgent {
        case "claude", "claudecode":
            kind = "claude"
            label = "Claude Code"
        case "codex":
            kind = "codex"
            label = "Codex"
        case "agy", "antigravity":
            kind = "agy"
            label = "Antigravity"
        default:
            return completion(["error": "Crew runs Claude Code, Codex, or agy."])
        }

        guard let source else { return completion(["error": "Crew isn't ready"]) }
        let computers = source.voiceComputers
        let all = agents
        let spokenComputer = (args["computer"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let comp: VoiceComputer
        if !spokenComputer.isEmpty {
            let want = NameMatcher.normalize(spokenComputer)
            var hits = computers.filter {
                $0.name.compare(spokenComputer, options: .caseInsensitive) == .orderedSame
                    || $0.id.compare(spokenComputer, options: .caseInsensitive) == .orderedSame
                    || NameMatcher.normalize($0.name) == want
            }
            if hits.isEmpty {
                hits = computers.filter { NameMatcher.normalize($0.name).contains(want) }
            }
            if hits.count == 1 {
                comp = hits[0]
            } else if hits.isEmpty {
                return completion(["error": .string("no computer called \(spokenComputer)"),
                                   "computers": JSON(computers.map(\.name))])
            } else {
                return completion(["error": "which computer?", "candidates": JSON(hits.map(\.name))])
            }
        } else {
            var chosen: VoiceComputer?
            if let focusedId = source.focusedAgent,
               let focusedAgent = all.first(where: { $0.id == focusedId }) {
                chosen = computers.first(where: { $0.connected && $0.name == focusedAgent.computer })
            }
            if let chosen {
                comp = chosen
            } else {
                let connected = computers.filter(\.connected)
                if connected.count == 1 {
                    comp = connected[0]
                } else if connected.isEmpty {
                    return completion(["error": "no computer is connected"])
                } else {
                    return completion(["error": "which computer?", "computers": JSON(connected.map(\.name))])
                }
            }
        }

        guard comp.connected else {
            return completion(["error": .string("\(comp.name) can't be reached right now")])
        }

        // Resolve bare project names (e.g. "FullDNA") against recent folders
        // first, then existing agents on this computer.
        var folder = (args["folder"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !folder.isEmpty && !folder.hasPrefix("~") && !folder.hasPrefix("/") && !folder.contains("/") {
            let want = NameMatcher.normalize(folder)
            let matches: ([String]) -> [String] = { pool in
                pool.filter { path in
                    let base = NameMatcher.basename(path)
                    return !base.isEmpty && NameMatcher.normalize(base) == want
                }
            }
            let recentHits = matches(comp.recent)
            if recentHits.count == 1 {
                folder = recentHits[0]
            } else if recentHits.isEmpty {
                var agentFolders: [String] = []
                for agent in all where agent.computer == comp.name && !agent.folder.isEmpty && !agentFolders.contains(agent.folder) {
                    agentFolders.append(agent.folder)
                }
                let agentHits = matches(agentFolders)
                if agentHits.count == 1 { folder = agentHits[0] }
            }
        }

        let displayName = (args["name"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let skip = args["skip_permissions"].bool == true
        let shownFolder = folder.isEmpty ? "~" : folder
        if skip && args["confirmed"].bool != true {
            let readback = "Start \(label) in \(shownFolder) on \(comp.name) with permission prompts off?"
            onAction?("Asked to confirm: \(readback)")
            return completion(["needs_confirmation": true, "readback": .string(readback)])
        }

        source.createAgent(computerId: comp.id, agent: kind, folder: folder, name: displayName, skipPermissions: skip) { [weak self] result in
            switch result {
            case .failed(let message):
                completion(["error": .string(message)])
            case .created(let createdName):
                let finalName = createdName.isEmpty ? label : createdName
                self?.onAction?("Started \(finalName) on \(comp.name)")
                completion([
                    "ok": true,
                    "name": .string(finalName),
                    "agent": .string(label),
                    "folder": .string(shownFolder),
                    "computer": .string(comp.name),
                ])
            }
        }
    }

    private func notifyUserTool(_ args: JSON) -> JSON {
        guard let source else { return ["error": "notifications aren't available"] }
        let message = (args["message"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return ["error": "message is required"] }
        let title = (args["title"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawTarget = (args["target"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let target = rawTarget.isEmpty ? "all" : rawTarget
        let res = source.notifyUser(title: title, message: message, target: target)
        guard res["ok"].bool == true else {
            return ["error": .string(res["error"].string ?? "notification failed")]
        }
        let resolvedTarget = res["target"].string ?? target
        let action: String
        switch resolvedTarget {
        case "phone": action = "Sent phone notification"
        case "desktop": action = "Sent desktop notification"
        default: action = "Sent notification"
        }
        onAction?(action)
        return res
    }
}

/// Announcements waiting to be said: the ones that need the person first,
/// one per agent.
public struct AnnouncementQueue {
    public private(set) var items: [Announcement] = []

    public init() {}

    public var isEmpty: Bool { items.isEmpty }

    public mutating func add(_ announcement: Announcement) {
        items.removeAll { $0.id == announcement.id }
        items.append(announcement)
    }

    /// All still-true announcements, needs-you first; empties the queue.
    public mutating func takeItems(stillTrue: (Announcement) -> Bool) -> [Announcement] {
        let ready = items.filter(stillTrue)
        items.removeAll()
        return ready.filter { $0.reason == .needsYou } + ready.filter { $0.reason == .done }
    }

    /// All of them, needs-you first, as one message; nil when none still
    /// hold.
    public mutating func take(stillTrue: (Announcement) -> Bool) -> String? {
        let ordered = takeItems(stillTrue: stillTrue)
        guard !ordered.isEmpty else { return nil }
        return ordered.map { "[crew] " + $0.text }.joined(separator: "\n")
    }
}
