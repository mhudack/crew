import Foundation

/// A computer summary persisted in the shared Keychain so the iOS Share Extension
/// can show the user's agents immediately and connect over SSH without waiting
/// for the main app to launch.
public struct ShareComputer: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var address: String
    public var hostKey: String?

    public init(id: String, name: String, address: String, hostKey: String? = nil) {
        self.id = id
        self.name = name
        self.address = address
        self.hostKey = hostKey
    }
}

/// An agent session summary persisted in the shared Keychain for the iOS Share
/// Extension's destination picker.
public struct ShareAgent: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var computerID: String
    public var computerName: String
    public var agentID: String
    public var name: String
    public var directory: String
    public var agentCLI: String
    public var phase: String
    public var title: String
    public var skipPermissions: Bool

    public var id: String { "\(computerID)/\(agentID)" }

    public var agentPhase: Agent.Phase {
        Agent.Phase(rawValue: phase) ?? .idle
    }

    public init(
        computerID: String,
        computerName: String,
        agentID: String,
        name: String,
        directory: String,
        agentCLI: String,
        phase: String,
        title: String = "",
        skipPermissions: Bool = false
    ) {
        self.computerID = computerID
        self.computerName = computerName
        self.agentID = agentID
        self.name = name
        self.directory = directory
        self.agentCLI = agentCLI
        self.phase = phase
        self.title = title.count > 120 ? String(title.prefix(119)) + "\u{2026}" : title
        self.skipPermissions = skipPermissions
    }

    public init(
        computerID: String,
        computerName: String,
        agent: Agent,
        displayPath: String
    ) {
        self.init(
            computerID: computerID,
            computerName: computerName,
            agentID: agent.id,
            name: agent.name,
            directory: displayPath,
            agentCLI: agent.agent,
            phase: agent.phase.rawValue,
            title: agent.title,
            skipPermissions: agent.skipPermissions
        )
    }
}

/// Where a shared screenshot, text snippet, or link should be delivered.
public enum ShareDestination: Codable, Equatable, Hashable, Sendable {
    case supervisor
    case agent(computerID: String, agentID: String)

    private enum CodingKeys: String, CodingKey {
        case kind, computerID, agentID
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "supervisor":
            self = .supervisor
        case "agent":
            let computerID = try container.decode(String.self, forKey: .computerID)
            let agentID = try container.decode(String.self, forKey: .agentID)
            self = .agent(computerID: computerID, agentID: agentID)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "Unknown ShareDestination kind: \(kind)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .supervisor:
            try container.encode("supervisor", forKey: .kind)
        case .agent(let computerID, let agentID):
            try container.encode("agent", forKey: .kind)
            try container.encode(computerID, forKey: .computerID)
            try container.encode(agentID, forKey: .agentID)
        }
    }
}

/// Lightweight snapshot of the user's computers, ordered agents, and Supervisor
/// configuration written by the main Crew app and read by the Share Extension.
public struct ShareSnapshot: Codable, Equatable, Sendable {
    public var computers: [ShareComputer]
    public var agents: [ShareAgent]
    public var sessionOrder: [String]
    public var supervisorPrimaryID: String
    public var supervisorAgent: String
    public var supervisorDevice: String
    public var updatedAt: Double

    public init(
        computers: [ShareComputer] = [],
        agents: [ShareAgent] = [],
        sessionOrder: [String] = [],
        supervisorPrimaryID: String = "",
        supervisorAgent: String = "claude",
        supervisorDevice: String = "",
        updatedAt: Double = Date().timeIntervalSince1970
    ) {
        self.computers = computers
        self.agents = agents
        self.sessionOrder = sessionOrder
        self.supervisorPrimaryID = supervisorPrimaryID
        self.supervisorAgent = supervisorAgent
        self.supervisorDevice = supervisorDevice
        self.updatedAt = updatedAt
    }

    /// The primary computer for the Supervisor: the chosen one if it's still in
    /// the computer list, otherwise the first computer.
    public var resolvedSupervisorPrimary: ShareComputer? {
        if !supervisorPrimaryID.isEmpty,
           let match = computers.first(where: { $0.id == supervisorPrimaryID }) {
            return match
        }
        return computers.first
    }

    public func computer(id: String) -> ShareComputer? {
        computers.first { $0.id == id }
    }

    public func agent(computerID: String, agentID: String) -> ShareAgent? {
        agents.first { $0.computerID == computerID && $0.agentID == agentID }
    }

    /// Returns true if the given destination still points to a known computer/agent.
    public func contains(_ destination: ShareDestination) -> Bool {
        switch destination {
        case .supervisor:
            return resolvedSupervisorPrimary != nil
        case .agent(let computerID, let agentID):
            return agent(computerID: computerID, agentID: agentID) != nil
        }
    }

    /// Merges fresh live agents from one connected computer while preserving
    /// agents from other computers and the user's flat Home-screen ordering.
    public func mergingLiveAgents(
        _ live: [Agent],
        forComputerID computerID: String,
        displayPath: (String) -> String
    ) -> ShareSnapshot {
        let computerName = computer(id: computerID)?.name ?? computerID
        let replaced = live.map {
            ShareAgent(
                computerID: computerID,
                computerName: computerName,
                agent: $0,
                displayPath: displayPath($0.directory)
            )
        }
        let others = agents.filter { $0.computerID != computerID }
        let combined = Self.orderAgents(others + replaced, computers: computers, sessionOrder: sessionOrder)
        var next = self
        next.agents = combined
        next.updatedAt = Date().timeIntervalSince1970
        return next
    }

    /// Orders agents across all computers using the user's saved flat
    /// `sessionOrder`, falling back to computer order then original offset.
    public static func orderAgents(
        _ agents: [ShareAgent],
        computers: [ShareComputer],
        sessionOrder: [String]
    ) -> [ShareAgent] {
        var orderRank: [String: Int] = [:]
        for (idx, key) in sessionOrder.enumerated() where orderRank[key] == nil {
            orderRank[key] = idx
        }
        var computerRank: [String: Int] = [:]
        for (idx, comp) in computers.enumerated() where computerRank[comp.id] == nil {
            computerRank[comp.id] = idx
        }
        return agents.enumerated()
            .sorted { lhs, rhs in
                let lRank = orderRank[lhs.element.id]
                let rRank = orderRank[rhs.element.id]
                switch (lRank, rRank) {
                case (let a?, let b?): return a < b
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil):
                    let lc = computerRank[lhs.element.computerID] ?? Int.max
                    let rc = computerRank[rhs.element.computerID] ?? Int.max
                    if lc != rc { return lc < rc }
                    return lhs.offset < rhs.offset
                }
            }
            .map(\.element)
    }

    /// Case-insensitive filter across agent name, host, directory, CLI, and title.
    public func filteredAgents(matching query: String) -> [ShareAgent] {
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return agents }
        let terms = clean.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        return agents.filter { agent in
            let haystack = [
                agent.name,
                agent.computerName,
                agent.directory,
                agent.agentCLI,
                agent.title,
            ].joined(separator: " ").lowercased()
            return terms.allSatisfy { haystack.contains($0) }
        }
    }

    /// True when the Supervisor row should be shown for the current search query.
    public func supervisorMatches(query: String) -> Bool {
        guard resolvedSupervisorPrimary != nil else { return false }
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return true }
        let terms = clean.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        let haystack = [
            "supervisor",
            supervisorAgent,
            resolvedSupervisorPrimary?.name ?? "",
        ].joined(separator: " ").lowercased()
        return terms.allSatisfy { haystack.contains($0) }
    }

    public func encoded() -> Data? {
        try? JSONEncoder().encode(self)
    }

    public static func decoded(_ data: Data) -> ShareSnapshot? {
        try? JSONDecoder().decode(ShareSnapshot.self, from: data)
    }
}
