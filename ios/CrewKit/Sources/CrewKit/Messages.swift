/// The protocol version this speaks: crewd/protocol.h's protocolVersion.
public let protocolVersion = 1

public struct Welcome: Equatable, Sendable {
    public var version: Int
    /// crewd's own version, such as "0.3.0". Empty from crewds before it.
    public var crewdVersion: String
    /// This computer's stable id, made once by crewd. Empty from older crewds.
    public var id: String
    /// True when crewd supports the non-intrusive `peek` request.
    public var supportsPeek: Bool
    /// True when crewd supports pasting binary images into a running agent (`pasteImage`).
    public var supportsPasteImage: Bool
    /// True when crewd supports session-less image uploads (`uploadImage`).
    public var supportsUploadImage: Bool
    /// True when crewd supports chunked media uploads (`uploadStart`/`uploadChunk`/`uploadFinish`) for images and videos.
    public var supportsUploadMedia: Bool
    /// True when crewd supports fleet-wide agent event subscriptions (`crewd --events`).
    public var supportsEvents: Bool
    /// True when crewd keeps agent-to-agent messages (`crewd --send`).
    public var supportsMessages: Bool
    /// True when crewd supports push notifications (`crewd --notify`).
    public var supportsNotify: Bool
    /// True when crewd supports fleet-wide Supervisor actions (`fleet_action`).
    public var supportsActions: Bool
    /// True when crewd can keep the Supervisor's stream, as the primary computer.
    public var supportsStream: Bool
    /// True when crewd can run the headless Supervisor CLI agent.
    public var supportsSupervisor: Bool
    /// True when crewd supports normalized non-terminal transcript streaming (`transcript_watch`).
    public var supportsTranscript: Bool
    public var host: String
    public var home: String

    init(_ message: CBOR) {
        version = message["v"].intValue
        crewdVersion = message["version"].string
        id = message["id"].string
        supportsPeek = message["peek"].bool
        supportsPasteImage = message["pasteImage"].bool
        supportsUploadImage = message["uploadImage"].bool
        supportsUploadMedia = message["uploadMedia"].bool
        supportsEvents = message["events"].bool
        supportsMessages = message["messages"].bool
        supportsNotify = message["notify"].bool
        supportsActions = message["actions"].bool
        supportsStream = message["stream"].bool
        supportsSupervisor = message["supervisor"].bool
        supportsTranscript = message["transcript"].bool
        host = message["host"].string
        home = message["home"].string
    }
}

/// An agent, as `sessions` and `meta` describe it.
public struct Agent: Identifiable, Equatable, Sendable {
    public enum Problem: Int, Sendable {
        case none = 0
        case cantStart = 1
        case noFolder = 2
        case notInstalled = 3
    }

    /// What the status dot shows.
    public enum Status: Equatable, Sendable {
        case notStarted
        case running
        case busy
        case attention
        case stopped
        case failed
    }

    public var id: String
    /// "claude", "codex" or "agy".
    public var agent: String
    public var directory: String
    public var name: String
    public var title: String
    public var skipPermissions: Bool
    public var started: Bool
    public var running: Bool
    public var exitCode: Int
    public var problem: Problem
    public var detail: String
    public var busy: Bool
    public var attention: Bool
    /// What the agent itself says it's doing (crewd 0.4): "working",
    /// "blocked", "done", "idle", or "" when it hasn't said, or the crewd
    /// is older and doesn't tell.
    public var activity: String
    public var observation: JSON
    /// Why it's blocked: "permission", "question", "auth", or "".
    public var kind: String
    /// What it says about it, such as the question it's asking, on one line
    /// and at most 200 characters; "" when nothing.
    public var message: String
    /// Concise live 1-line summary of what the agent is currently doing or
    /// its latest substantive reply/question.
    public var statusText: String
    /// Running background tasks reported by the CLI (e.g. agy "2 task(s)").
    public var bgTasks: Int
    /// True when the agent is at its prompt and its last reply asks a question.
    public var awaitingReply: Bool
    /// Unix epoch ms of last meaningful activity/status change (0 if unknown).
    public var lastActivityAt: Int64
    /// Its last report was an error.
    public var failed: Bool

    /// The one thing worth knowing about an agent, most pressing first, as
    /// the window's Session works it out (src/session.cpp).
    public enum Phase: String, Sendable {
        case notStarted
        case failed
        case stopped
        case blocked
        case working
        /// Finished, and nobody has looked yet.
        case unread
        case idle
    }

    public init(_ meta: CBOR) {
        id = meta["id"].string
        agent = meta["agent"].string
        directory = meta["dir"].string
        name = meta["name"].string
        title = meta["title"].string
        skipPermissions = meta["skip"].bool
        started = meta["started"].bool
        running = meta["running"].bool
        exitCode = meta["exit"].intValue
        problem = Problem(rawValue: meta["problem"].intValue) ?? .cantStart
        detail = meta["detail"].string
        busy = meta["busy"].bool
        attention = meta["attention"].bool
        // Older crewds send none of these; they read as "hasn't said".
        activity = meta["activity"].string
        kind = meta["kind"].string
        observation = meta["observation"].json
        let messageText = meta["msg"].string
        message = Agent.oneLine(messageText.isEmpty ? meta["observation"]["request"]["question"].string : messageText)
        let rawStatus = meta["status"].string
        statusText = Agent.oneLine(rawStatus.isEmpty ? message : rawStatus)
        bgTasks = max(0, meta["bgTasks"].intValue)
        awaitingReply = meta["awaitingReply"].bool
        lastActivityAt = Int64(meta["lastActivityAt"].intValue)
        failed = meta["failed"].bool
    }

    public init(
        id: String,
        agent: String,
        directory: String,
        name: String,
        title: String = "",
        skipPermissions: Bool = false,
        started: Bool = true,
        running: Bool = true,
        exitCode: Int = 0,
        problem: Problem = .none,
        detail: String = "",
        busy: Bool = false,
        attention: Bool = false,
        activity: String = "idle",
        observation: JSON = .null,
        kind: String = "",
        message: String = "",
        statusText: String = "",
        bgTasks: Int = 0,
        awaitingReply: Bool = false,
        lastActivityAt: Int64 = 0,
        failed: Bool = false
    ) {
        self.id = id
        self.agent = agent
        self.directory = directory
        self.name = name
        self.title = title
        self.skipPermissions = skipPermissions
        self.started = started
        self.running = running
        self.exitCode = exitCode
        self.problem = problem
        self.detail = detail
        self.busy = busy
        self.attention = attention
        self.activity = activity
        self.observation = observation
        self.kind = kind
        self.message = message
        self.statusText = statusText.isEmpty ? message : statusText
        self.bgTasks = bgTasks
        self.awaitingReply = awaitingReply
        self.lastActivityAt = lastActivityAt
        self.failed = failed
    }

    static func oneLine(_ text: String) -> String {
        let words = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
        let line = words.joined(separator: " ")
        return line.count > 200 ? String(line.prefix(199)) + "\u{2026}" : line
    }

    public var phase: Phase {
        if !started { return .notStarted }
        if problem != .none || failed || (!running && exitCode != 0) { return .failed }
        if !running { return .stopped }
        if activity == "blocked" { return .blocked }
        if activity == "working" || (activity.isEmpty && busy) { return .working }
        if attention { return .unread }
        return .idle
    }

    /// It's waiting for the person: a question, a permission, a sign-in.
    public var needsYou: Bool { running && activity == "blocked" }

    public var agentName: String { Agent.displayName(agent) }

    public static func displayName(_ agent: String) -> String {
        switch agent {
        case "claude": return "Claude Code"
        case "codex": return "Codex"
        case "agy": return "Antigravity"
        default: return agent
        }
    }

    public static let kinds = ["claude", "codex", "agy"]

    public var status: Status {
        if problem != .none { return .failed }
        if attention || needsYou { return .attention }
        if running {
            if failed { return .failed }
            return activity == "working" || (activity.isEmpty && busy) ? .busy : .running
        }
        if !started { return .notStarted }
        return exitCode == 0 ? .stopped : .failed
    }

    /// Why it isn't running, in words; empty when there's nothing to say.
    public var error: String {
        switch problem {
        case .none: return started && !running && exitCode != 0 ? "It stopped, with exit code \(exitCode)." : ""
        case .cantStart: return "Couldn't start a terminal: \(detail)"
        case .noFolder: return "The folder \(directory) can't be opened."
        case .notInstalled: return "\(detail) isn't installed, or isn't on the PATH."
        }
    }
}

/// Why `create` didn't make an agent.
public struct CreateProblem: Error, Equatable, Sendable {
    /// "agent", "missing" or "file"; "unreachable" when crewd went away.
    public var code: String
    public var argument: String

    public var message: String {
        switch code {
        case "agent": return "\(argument) isn't an agent Crew knows."
        case "missing": return "There's no folder \(argument)."
        case "file": return "\(argument) is a file, not a folder."
        default: return "The computer couldn't be reached."
        }
    }
}

/// Keys, as libvterm numbers them.
public enum Key: Int, Sendable {
    case enter = 1, tab, backspace, escape, up, down, left, right, insert, delete, home, end, pageUp, pageDown

    public static func function(_ n: Int) -> Int { 256 + n }
}

public struct Modifiers: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let shift = Modifiers(rawValue: 1)
    public static let alt = Modifiers(rawValue: 2)
    public static let control = Modifiers(rawValue: 4)
}

/// A push notification broadcast by crewd (`t == "notify"`).
public struct CrewNotification: Identifiable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var body: String
    /// "all", "desktop", or "phone".
    public var target: String
    public var from: String
    public var fromId: String
    public var computer: String
    public var at: Int64

    public init(id: String, title: String, body: String, target: String = "all",
                from: String = "", fromId: String = "", computer: String = "", at: Int64 = 0) {
        self.id = id
        self.title = title
        self.body = body
        self.target = target
        self.from = from
        self.fromId = fromId
        self.computer = computer
        self.at = at
    }

    init(_ message: CBOR) {
        id = message["id"].string
        title = message["title"].string
        body = message["body"].string
        let rawTarget = message["target"].string
        target = rawTarget.isEmpty ? "all" : rawTarget
        from = message["from"].string
        fromId = message["from_id"].string
        computer = message["computer"].string
        at = message["at"].int ?? 0
    }
}
