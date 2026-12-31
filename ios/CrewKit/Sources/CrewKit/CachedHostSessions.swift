import Foundation

/// Lightweight on-disk snapshot of one computer's last-known sessions and home
/// directory, loaded synchronously on launch so the iOS Home screen renders all
/// sessions in place (with a calm "Connecting" indicator) instead of jumping
/// around as each SSH connection comes up.
public struct CachedHostSessions: Codable, Equatable, Sendable {
    public struct CachedAgent: Codable, Equatable, Sendable {
        public var id: String
        public var agent: String
        public var directory: String
        public var name: String
        public var title: String
        public var statusText: String?
        public var skipPermissions: Bool
        public var started: Bool
        public var running: Bool

        public init(from live: Agent) {
            id = live.id
            agent = live.agent
            directory = live.directory
            name = live.name
            title = live.title
            statusText = live.statusText.isEmpty ? nil : live.statusText
            skipPermissions = live.skipPermissions
            started = live.started
            running = live.running
        }

        /// Reconstructs a calm placeholder `Agent` for pre-connect rendering
        /// (never reviving stale transient alerts like `needsYou` or `failed`).
        public func toPlaceholderAgent() -> Agent {
            Agent(
                id: id,
                agent: agent,
                directory: directory,
                name: name,
                title: title,
                skipPermissions: skipPermissions,
                started: started,
                running: running,
                activity: "idle",
                statusText: statusText ?? ""
            )
        }
    }

    public var home: String
    public var agents: [CachedAgent]
    public var recent: [String]

    public init(home: String = "", agents: [CachedAgent] = [], recent: [String] = []) {
        self.home = home
        self.agents = agents
        self.recent = recent
    }

    public init(home: String, liveAgents: [Agent], recent: [String]) {
        self.home = home
        self.agents = liveAgents.map(CachedAgent.init(from:))
        self.recent = recent
    }

    public func displayPath(_ path: String) -> String {
        guard !home.isEmpty, home != "/" else { return path }
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }
}
