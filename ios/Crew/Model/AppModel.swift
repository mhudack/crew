import CrewKit
import CrewSSH
import Foundation
import Network
import Observation

/// Everything the app shows: the computers, a connection to each, and
/// where the user is.
@MainActor
@Observable
final class AppModel {
    private(set) var computers: [Computer] = []
    private(set) var hosts: [String: HostModel] = [:]
    /// User-defined flat ordering of sessions across all hosts (`"<computerId>/<agentId>"`).
    private(set) var sessionOrder: [String] = []
    /// The phone's ssh key; nil, with `keyError`, if the keychain refused.
    private(set) var key: PhoneKey?
    private(set) var keyError: String?
    var path: [AppRoute] = [] {
        didSet {
            if path.last != oldValue.last {
                onFocusChanged?()
            }
        }
    }

    var focusedAgent: AgentRef? { path.last?.agentRef }
    var isViewingSupervisor: Bool { path.last == .supervisor }
    /// Some computer's state or agents changed (for the voice supervisor).
    @ObservationIgnored var onAgentsChanged: (() -> Void)?
    /// An agent's rendered terminal output changed (qualified id).
    @ObservationIgnored var onScreenChanged: ((String) -> Void)?
    /// The focused agent on screen changed.
    @ObservationIgnored var onFocusChanged: (() -> Void)?
    /// Relayed `crewd --config` request from any connected host.
    @ObservationIgnored var onConfigRequest: ((JSON) -> JSON)?
    /// The Supervisor's stream, from a computer's crewd, by computer id.
    @ObservationIgnored var onStream: ((String, [JSON], Bool, [String]) -> Void)?
    /// A push notification broadcast by a computer's crewd, by computer id.
    @ObservationIgnored var onNotification: ((String, CrewNotification) -> Void)?
    /// Any computer's agents, connection state, or pending messages changed (for StreamModel).
    @ObservationIgnored var onFleetChanged: (() -> Void)?
    /// Computers currently subscribing to fleet-wide agent events (`crewd --events`).
    @ObservationIgnored private var fleetWatchers: Set<String> = []
    @ObservationIgnored private var fleetTracked: [String: JSON] = [:]
    /// Sync model that mirrors local directory edits to the hub when signed in.
    @ObservationIgnored weak var sync: SyncModel?
    /// Config model for Supervisor primary/agent metadata in the Share Extension snapshot.
    @ObservationIgnored weak var config: ConfigModel?
    @ObservationIgnored private var shareSnapshotTask: Task<Void, Never>?
    @ObservationIgnored private var lastPublishedShareSnapshot: ShareSnapshot?
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private let pathQueue = DispatchQueue(label: "com.hudack.crew.netpath")
    @ObservationIgnored private var lastNetworkSignature: String?

    init() {
        do {
            key = try PhoneKey.load()
        } catch {
            keyError = String(describing: error)
        }
        computers = ComputerStore.load()
        sessionOrder = UserDefaults.standard.stringArray(forKey: Self.sessionOrderKey) ?? []
        for computer in computers {
            makeHost(computer)
            if computer.hostKey == nil {
                hosts[computer.id]?.setInstallWhenMissing(true)
            }
        }
        startNetworkMonitor()
    }

    private func startNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else {
                Task { @MainActor [weak self] in self?.lastNetworkSignature = "unsatisfied" }
                return
            }
            let interfaces = path.availableInterfaces.map { "\($0.type)" }.sorted().joined(separator: ",")
            let sig = "satisfied:\(interfaces):\(path.isExpensive):\(path.isConstrained)"
            Task { @MainActor [weak self] in
                guard let self else { return }
                let prev = self.lastNetworkSignature
                self.lastNetworkSignature = sig
                // Trigger immediate reconnect/liveness check on transitions back online
                // or interface switches (Wi-Fi <-> Cellular).
                if let prev, prev != sig {
                    for host in self.hosts.values {
                        host.handleNetworkAvailable()
                    }
                }
            }
        }
        pathMonitor.start(queue: pathQueue)
    }

    private func makeHost(_ computer: Computer) {
        guard let key else { return }
        let host = HostModel(computer: computer, key: key)
        host.onHostKey = { [weak self] hostKey in self?.pin(computer.id, hostKey) }
        host.onChange = { [weak self] in
            self?.onAgentsChanged?()
            self?.onFleetChanged?()
            self?.publishFleetDiff()
            self?.scheduleShareSnapshotPublish()
        }
        host.onMessages = { [weak self] in
            self?.onFleetChanged?()
        }
        host.onScreenChange = { [weak self] id in self?.onScreenChanged?(id) }
        host.onConfigRequest = { [weak self] req in
            self?.onConfigRequest?(req) ?? ["ok": false, "error": "config isn't available"]
        }
        host.onFleetRequest = { [weak self] in
            self?.fleetSnapshotResponse() ?? ["scope": "fleet", "agents": []]
        }
        host.onFleetWatch = { [weak self] active in
            self?.setHostFleetWatch(computer.id, active: active)
        }
        host.onAgentSendRequest = { [weak self] req, reply in
            self?.handleAgentSend(source: computer.id, request: req, reply: reply)
        }
        host.onFleetActionRequest = { [weak self] req, reply in
            self?.handleFleetAction(source: computer.id, request: req, reply: reply)
        }
        host.onStream = { [weak self] entries, reset, seen in
            self?.onStream?(computer.id, entries, reset, seen)
        }
        host.onNotification = { [weak self] notification in
            self?.onNotification?(computer.id, notification)
        }
        hosts[computer.id] = host
    }

    /// The hosts, in the order of the computers.
    var orderedHosts: [HostModel] { computers.compactMap { hosts[$0.id] } }

    func host(_ id: String) -> HostModel? { hosts[id] }

    // MARK: Computers

    func add(name: String, address: String) -> Computer {
        let computer = Computer(name: name.isEmpty ? address : name, address: address)
        computers.append(computer)
        ComputerStore.save(computers)
        makeHost(computer)
        hosts[computer.id]?.setInstallWhenMissing(true)
        hosts[computer.id]?.connect()
        scheduleShareSnapshotPublish()
        let entry = DirectoryComputer(id: computer.id, name: computer.name, address: computer.address)
        sync?.enqueueMutation { list in
            guard !list.contains(where: { $0.id == entry.id }) else { return list }
            return list + [entry]
        }
        return computer
    }

    func remove(_ id: String) {
        hosts[id]?.disconnect()
        hosts[id]?.clearCachedSessions()
        hosts[id] = nil
        fleetWatchers.remove(id)
        if fleetWatchers.isEmpty { fleetTracked.removeAll() }
        computers.removeAll { $0.id == id }
        onAgentsChanged?()
        publishFleetDiff()
        path.removeAll { $0.agentRef?.computer == id }
        pruneSessionOrder(removedComputers: [id])
        ComputerStore.save(computers)
        scheduleShareSnapshotPublish()
        sync?.enqueueMutation { list in
            list.filter { $0.id != id }
        }
    }

    func rename(_ id: String, to name: String) {
        guard let index = computers.firstIndex(where: { $0.id == id }),
              !name.isEmpty,
              computers[index].name != name else { return }
        computers[index].name = name
        ComputerStore.save(computers)
        hosts[id]?.update(computers[index])
        publishFleetDiff()
        scheduleShareSnapshotPublish()
        sync?.enqueueMutation { list in
            list.map { item in
                guard item.id == id else { return item }
                var updated = item
                updated.name = name
                return updated
            }
        }
    }

    func move(from source: IndexSet, to destination: Int) {
        let moving = source.sorted()
        let moved = moving.map { computers[$0] }
        for index in moving.reversed() { computers.remove(at: index) }
        let target = destination - moving.filter { $0 < destination }.count
        computers.insert(contentsOf: moved, at: max(0, min(target, computers.count)))
        ComputerStore.save(computers)
        scheduleShareSnapshotPublish()
        let orderedIDs = computers.map(\.id)
        sync?.enqueueMutation { list in
            let byID = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
            var result: [DirectoryComputer] = []
            var seen: Set<String> = []
            for id in orderedIDs {
                if let item = byID[id], seen.insert(id).inserted {
                    result.append(item)
                }
            }
            for item in list where !seen.contains(item.id) {
                result.append(item)
            }
            return result
        }
    }

    /// Reconciles the local computers with the synced hub directory,
    /// preserving local host key pins and keeping unchanged connections alive.
    func reconcile(_ remote: [DirectoryComputer]) {
        let existingByID = Dictionary(uniqueKeysWithValues: computers.map { ($0.id, $0) })
        var hostKeyByAddress: [String: String] = [:]
        for existing in computers {
            if let hostKey = existing.hostKey, hostKeyByAddress[existing.address] == nil {
                hostKeyByAddress[existing.address] = hostKey
            }
        }

        var next: [Computer] = []
        var seenIDs: Set<String> = []
        for entry in remote where seenIDs.insert(entry.id).inserted {
            let pinnedHostKey = existingByID[entry.id]?.hostKey ?? hostKeyByAddress[entry.address]
            next.append(Computer(id: entry.id, name: entry.name, address: entry.address, hostKey: pinnedHostKey))
        }

        let removedIDs = Set(hosts.keys).subtracting(seenIDs)
        for id in removedIDs {
            hosts[id]?.disconnect()
            hosts[id]?.clearCachedSessions()
            hosts[id] = nil
        }
        if !removedIDs.isEmpty {
            path.removeAll { route in
                route.agentRef.map { removedIDs.contains($0.computer) } ?? false
            }
            pruneSessionOrder(removedComputers: removedIDs)
        }

        let changed = next != computers || !removedIDs.isEmpty
        computers = next
        if changed {
            ComputerStore.save(computers)
        }

        var hostsChanged = !removedIDs.isEmpty
        for computer in computers {
            if let existing = hosts[computer.id] {
                if existing.computer.address != computer.address || existing.computer.hostKey != computer.hostKey {
                    existing.disconnect()
                    hosts[computer.id] = nil
                    makeHost(computer)
                    hosts[computer.id]?.connect()
                    hostsChanged = true
                } else if existing.computer != computer {
                    existing.update(computer)
                    hostsChanged = true
                }
            } else {
                makeHost(computer)
                if computer.hostKey == nil {
                    hosts[computer.id]?.setInstallWhenMissing(true)
                }
                hosts[computer.id]?.connect()
                hostsChanged = true
            }
        }

        if hostsChanged {
            onAgentsChanged?()
            publishFleetDiff()
            scheduleShareSnapshotPublish()
        }
    }

    private func pin(_ id: String, _ hostKey: String) {
        guard let index = computers.firstIndex(where: { $0.id == id }), computers[index].hostKey == nil else { return }
        computers[index].hostKey = hostKey
        ComputerStore.save(computers)
        hosts[id]?.update(computers[index])
        publishFleetDiff()
        scheduleShareSnapshotPublish()
    }

    // MARK: Connecting

    /// When the app comes to the screen: iOS will have closed every
    /// connection while it was away.
    func connectAll() {
        for host in hosts.values { host.connect() }
    }

    func disconnectAll() {
        for host in hosts.values { host.disconnect() }
    }

    func focusFromNotification(agentId: String, computer: String) {
        if agentId == "supervisor" {
            path = [.supervisor]
            return
        }
        if !agentId.isEmpty {
            for host in orderedHosts where host.agent(agentId) != nil {
                path = [.agent(AgentRef(computer: host.computer.id, agent: agentId))]
                return
            }
        }
        if !computer.isEmpty {
            let low = computer.lowercased()
            if let host = orderedHosts.first(where: { $0.name.lowercased() == low || $0.computer.id == computer }),
               let first = host.agents.first {
                path = [.agent(AgentRef(computer: host.computer.id, agent: first.id))]
            }
        }
    }

    // MARK: Agents

    struct Entry: Identifiable {
        let host: HostModel
        let agent: Agent
        let id: AgentRef

        var orderKey: String { "\(id.computer)/\(id.agent)" }

        @MainActor init(host: HostModel, agent: Agent) {
            self.host = host
            self.agent = agent
            id = AgentRef(computer: host.computer.id, agent: agent.id)
        }
    }

    private static let sessionOrderKey = "sessionOrder"

    /// All sessions across all hosts in the user's flat custom order.
    var orderedEntries: [Entry] {
        let all = orderedHosts.flatMap { host in
            host.agents.map { Entry(host: host, agent: $0) }
        }
        guard !sessionOrder.isEmpty else { return all }
        var rank: [String: Int] = [:]
        for (index, key) in sessionOrder.enumerated() where rank[key] == nil {
            rank[key] = index
        }
        return all.enumerated()
            .sorted { lhs, rhs in
                let lRank = rank[lhs.element.orderKey]
                let rRank = rank[rhs.element.orderKey]
                switch (lRank, rRank) {
                case (let a?, let b?): return a < b
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return lhs.offset < rhs.offset
                }
            }
            .map(\.element)
    }

    /// Reorders the flat session list and persists it locally, while preserving
    /// remembered positions for sessions on hosts that are currently offline.
    func moveSessions(from source: IndexSet, to destination: Int) {
        var visibleKeys = orderedEntries.map(\.orderKey)
        visibleKeys.move(fromOffsets: source, toOffset: destination)
        let visibleSet = Set(visibleKeys)
        let offlineComputerIDs = Set(
            orderedHosts
                .filter { $0.state != .connected && $0.agents.isEmpty }
                .map(\.computer.id)
        )
        let preservedOffline = sessionOrder.filter { key in
            guard !visibleSet.contains(key), let slash = key.firstIndex(of: "/") else { return false }
            let compID = String(key[..<slash])
            return offlineComputerIDs.contains(compID)
        }
        sessionOrder = visibleKeys + preservedOffline
        UserDefaults.standard.set(sessionOrder, forKey: Self.sessionOrderKey)
        scheduleShareSnapshotPublish()
    }

    // MARK: Share Extension Snapshot

    /// Debounced publish of computers, ordered agents, and Supervisor config to
    /// the shared Keychain so the iOS Share Extension opens instantly.
    func scheduleShareSnapshotPublish() {
        shareSnapshotTask?.cancel()
        shareSnapshotTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            self?.publishShareSnapshotNow()
        }
    }

    /// Immediately writes the latest snapshot to the shared Keychain, preserving
    /// previously cached agents for computers that are currently offline.
    func publishShareSnapshotNow() {
        shareSnapshotTask?.cancel()
        shareSnapshotTask = nil

        let previous = lastPublishedShareSnapshot ?? ShareKeychainStore.loadSnapshot()
        let shareComputers = computers.map {
            ShareComputer(id: $0.id, name: $0.name, address: $0.address, hostKey: $0.hostKey)
        }
        let validComputerIDs = Set(computers.map(\.id))

        var combinedAgents: [ShareAgent] = []
        var preservedComputerIDs: Set<String> = []
        for host in orderedHosts {
            if host.state != .connected && host.agents.isEmpty {
                preservedComputerIDs.insert(host.computer.id)
                continue
            }
            for agent in host.agents {
                combinedAgents.append(
                    ShareAgent(
                        computerID: host.computer.id,
                        computerName: host.name,
                        agent: agent,
                        displayPath: host.displayPath(agent.directory)
                    )
                )
            }
        }
        if let previous, !preservedComputerIDs.isEmpty {
            let computerNames = Dictionary(uniqueKeysWithValues: computers.map { ($0.id, $0.name) })
            for oldAgent in previous.agents where preservedComputerIDs.contains(oldAgent.computerID) && validComputerIDs.contains(oldAgent.computerID) {
                var refreshed = oldAgent
                if let name = computerNames[oldAgent.computerID] {
                    refreshed.computerName = name
                }
                combinedAgents.append(refreshed)
            }
        }

        let orderedAgents = ShareSnapshot.orderAgents(
            combinedAgents,
            computers: shareComputers,
            sessionOrder: sessionOrder
        )

        let defaults = UserDefaults.standard
        let device: String
        if let existing = defaults.string(forKey: "supervisorDevice"), !existing.isEmpty {
            device = existing
        } else {
            let generated = String(UUID().uuidString.prefix(8)).lowercased()
            defaults.set(generated, forKey: "supervisorDevice")
            device = generated
        }

        let snapshot = ShareSnapshot(
            computers: shareComputers,
            agents: orderedAgents,
            sessionOrder: sessionOrder,
            supervisorPrimaryID: config?.supervisorPrimary ?? "",
            supervisorAgent: config?.supervisorAgent ?? "claude",
            supervisorDevice: device,
            updatedAt: Date().timeIntervalSince1970
        )

        // Skip redundant Keychain writes when nothing material changed.
        if let previous,
           previous.computers == snapshot.computers,
           previous.agents == snapshot.agents,
           previous.sessionOrder == snapshot.sessionOrder,
           previous.supervisorPrimaryID == snapshot.supervisorPrimaryID,
           previous.supervisorAgent == snapshot.supervisorAgent,
           previous.supervisorDevice == snapshot.supervisorDevice {
            lastPublishedShareSnapshot = previous
            return
        }

        lastPublishedShareSnapshot = snapshot
        ShareKeychainStore.saveSnapshot(snapshot)
    }

    private func pruneSessionOrder(removedComputers: Set<String>) {
        guard !removedComputers.isEmpty, !sessionOrder.isEmpty else { return }
        sessionOrder.removeAll { key in
            guard let slash = key.firstIndex(of: "/") else { return false }
            return removedComputers.contains(String(key[..<slash]))
        }
        UserDefaults.standard.set(sessionOrder, forKey: Self.sessionOrderKey)
    }

    /// Agents that want you, on every connected computer.
    var waiting: [Entry] {
        orderedEntries.filter { $0.host.isLive && ($0.agent.attention || $0.agent.needsYou) }
    }

    var connectedHosts: [HostModel] { orderedHosts.filter { $0.state == .connected } }

    // MARK: Fleet Events (`crewd --agents` / `crewd --events`)

    private func fleetAgentInfo(host: HostModel, agent: Agent) -> JSON {
        let reachable = host.state == .connected
        let state = VoiceAgent.state(of: agent, reachable: reachable).rawValue
        let phase = reachable ? agent.phase.rawValue : "offline"
        var question = agent.message
        if question.isEmpty && state == "needs you" {
            question = agent.kind == "permission" ? "permission to go on"
                : agent.kind == "auth" ? "signing in" : "an answer"
        }
        let focused = focusedAgent == AgentRef(computer: host.computer.id, agent: agent.id)
        var obj: [String: JSON] = [
            "id": .string(agent.id),
            "host": .string(host.computer.id),
            "computer": .string(host.name),
            "name": .string(agent.name),
            "agent": .string(agent.agent),
            "folder": .string(host.displayPath(agent.directory)),
            "state": .string(state),
            "phase": .string(phase),
            "activity": .string(agent.activity),
            "running": .bool(agent.running),
            "busy": .bool(agent.busy),
            "attention": .bool(agent.attention),
            "failed": .bool(agent.failed),
            "reachable": .bool(reachable),
            "focused": .bool(focused),
        ]
        if !agent.kind.isEmpty { obj["kind"] = .string(agent.kind) }
        if !question.isEmpty { obj["question"] = .string(question) }
        if !agent.title.isEmpty { obj["title"] = .string(agent.title) }
        let req = agent.observation["request"]
        if case .object = req { obj["request"] = req }
        if let screen = host.connection.screens[agent.id] {
            let tail = screen.text
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
                .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                .suffix(10)
                .joined(separator: "\n")
            if !tail.isEmpty { obj["screen_tail"] = .string(tail) }
        }
        return .object(obj)
    }

    private func fleetAgentsJson() -> [JSON] {
        orderedHosts.flatMap { host in
            host.agents.map { fleetAgentInfo(host: host, agent: $0) }
        }
    }

    private func fleetComputersJson() -> [JSON] {
        orderedHosts.map { host in
            .object([
                "id": .string(host.connection.welcome?.id ?? host.computer.id),
                "key": .string(host.computer.id),
                "name": .string(host.name),
                "local": .bool(false),
                "connected": .bool(host.state == .connected),
                "recent": .array(host.recent.map { .string($0) }),
            ])
        }
    }

    private func fleetSnapshotResponse() -> JSON {
        .object([
            "scope": .string("fleet"),
            "agents": .array(fleetAgentsJson()),
            "computers": .array(fleetComputersJson()),
        ])
    }

    private func setHostFleetWatch(_ hostId: String, active: Bool) {
        if active {
            if fleetWatchers.isEmpty {
                fleetTracked.removeAll()
                for host in orderedHosts {
                    for agent in host.agents {
                        fleetTracked["\(host.computer.id)/\(agent.id)"] = fleetAgentInfo(host: host, agent: agent)
                    }
                }
            }
            fleetWatchers.insert(hostId)
            hosts[hostId]?.sendFleetSnapshot(fleetAgentsJson())
        } else {
            fleetWatchers.remove(hostId)
            if fleetWatchers.isEmpty { fleetTracked.removeAll() }
        }
    }

    private static func fleetAgentChanged(_ prev: JSON, _ next: JSON) -> Bool {
        if prev["state"].string != next["state"].string
            || prev["phase"].string != next["phase"].string
            || prev["question"].string != next["question"].string
            || prev["kind"].string != next["kind"].string
            || prev["name"].string != next["name"].string
            || prev["running"].bool != next["running"].bool
            || prev["failed"].bool != next["failed"].bool
            || prev["reachable"].bool != next["reachable"].bool {
            return true
        }
        return prev["request"]["id"].string != next["request"]["id"].string
    }

    private func publishFleetDiff() {
        guard !fleetWatchers.isEmpty else { return }
        var next: [String: JSON] = [:]
        var events: [(event: String, agent: JSON, prevState: String?, prevPhase: String?)] = []
        for host in orderedHosts {
            for agent in host.agents {
                let key = "\(host.computer.id)/\(agent.id)"
                let info = fleetAgentInfo(host: host, agent: agent)
                if let prev = fleetTracked[key] {
                    if Self.fleetAgentChanged(prev, info) {
                        events.append(("state", info, prev["state"].string, prev["phase"].string))
                    }
                } else {
                    events.append(("added", info, nil, nil))
                }
                next[key] = info
            }
        }
        for (key, prev) in fleetTracked where next[key] == nil {
            events.append(("removed", prev, nil, nil))
        }
        fleetTracked = next
        guard !events.isEmpty else { return }
        for watcherId in fleetWatchers {
            guard let watcher = hosts[watcherId], watcher.state == .connected else { continue }
            for e in events {
                watcher.sendFleetEvent(event: e.event, agent: e.agent, prevState: e.prevState, prevPhase: e.prevPhase)
            }
        }
    }

    // MARK: Relayed Agent Messaging & Fleet Actions

    private func hostMatches(_ host: HostModel, computer: String) -> Bool {
        if computer.isEmpty { return true }
        let lower = computer.lowercased()
        return host.computer.id.lowercased() == lower
            || (host.connection.welcome?.id.lowercased() == lower)
            || host.name.lowercased().contains(lower)
    }

    private func handleAgentSend(source sourceId: String, request: JSON, reply: @escaping (JSON) -> Void) {
        let sourceHost = hosts[sourceId]
        var fromObj = request["from"].object ?? [:]
        if let name = sourceHost?.name { fromObj["computer"] = .string(name) }
        let fromId = fromObj["id"]?.string ?? ""
        let to = (request["to"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let computer = (request["computer"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        var found: [(HostModel, Agent)] = []
        for host in orderedHosts {
            guard hostMatches(host, computer: computer) else { continue }
            for agent in host.agents {
                if host.computer.id == sourceId && agent.id == fromId { continue }
                if agent.id == to || agent.name.caseInsensitiveCompare(to) == .orderedSame {
                    found.append((host, agent))
                }
            }
        }
        if found.isEmpty {
            let suffix = computer.isEmpty ? "" : " on \(computer)"
            reply(["ok": false, "error": .string("No agent called \"\(to)\"\(suffix). `crewd --agents` lists them.")])
            return
        }
        if found.count > 1 {
            let list = found.map { "\($0.1.name) on \($0.0.name) (\($0.1.id))" }.joined(separator: ", ")
            reply(["ok": false, "error": .string("Several agents are called \"\(to)\": \(list). Use the id, or --computer.")])
            return
        }
        let (dest, target) = found[0]
        guard dest.state == .connected else {
            reply(["ok": false, "error": .string("\(target.name) is on \(dest.name), which isn't connected.")])
            return
        }
        guard dest.connection.welcome?.supportsMessages == true else {
            reply(["ok": false, "error": .string("\(target.name) is on \(dest.name), whose crewd is too old for messages.")])
            return
        }
        dest.connection.agentMessage(from: .object(fromObj), to: target.id, text: request["text"].string ?? "") { result in
            MainActor.assumeIsolated {
                var out = result.object ?? ["ok": false]
                if var toMap = out["to"]?.object {
                    toMap["computer"] = .string(dest.name)
                    out["to"] = .object(toMap)
                }
                out.removeValue(forKey: "t")
                out.removeValue(forKey: "r")
                reply(.object(out))
            }
        }
    }

    private func handleFleetAction(source sourceId: String, request: JSON, reply: @escaping (JSON) -> Void) {
        let action = (request["action"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let computer = (request["computer"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let confirmed = request["confirmed"].bool ?? false

        if action == "start" {
            let dest: HostModel?
            if computer.isEmpty {
                dest = hosts[sourceId]
            } else {
                let matched = orderedHosts.filter { hostMatches($0, computer: computer) }
                if matched.isEmpty {
                    reply(["ok": false, "error": .string("No computer called \"\(computer)\".")])
                    return
                }
                if matched.count > 1 {
                    reply(["ok": false, "error": .string("Several computers match \"\(computer)\". Be more specific.")])
                    return
                }
                dest = matched[0]
            }
            guard let targetHost = dest, targetHost.state == .connected else {
                reply(["ok": false, "error": .string("\(dest?.name ?? computer) isn't connected.")])
                return
            }
            let agentType = (request["agent"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let dir = (request["dir"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (request["name"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let skip = request["skip"].bool ?? false
            let crewdId = targetHost.connection.welcome?.id ?? ""
            if skip && !confirmed {
                let label = name.isEmpty ? agentType : name
                reply([
                    "ok": true,
                    "needsApproval": true,
                    "reason": "unprompted",
                    "summary": .string("Start \(label) without permission prompts on \(targetHost.name) in \(dir)"),
                    "target": ["host": .string(crewdId), "computer": .string(targetHost.name), "agent": .string(label)],
                ])
                return
            }
            targetHost.connection.create(agent: agentType, directory: dir, name: name, skipPermissions: skip) { res in
                MainActor.assumeIsolated {
                    switch res {
                    case .success(let id):
                        reply([
                            "ok": true, "id": .string(id),
                            "name": .string(name.isEmpty ? agentType : name),
                            "agent": .string(agentType), "dir": .string(dir),
                            "host": .string(crewdId), "computer": .string(targetHost.name),
                        ])
                    case .failure(let problem):
                        reply(["ok": false, "error": .string("Couldn't start agent: \(problem.code) \(problem.argument)".trimmingCharacters(in: .whitespaces))])
                    }
                }
            }
            return
        }

        let spec = (request["agent"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spec.isEmpty else {
            reply(["ok": false, "error": "Specify which agent."])
            return
        }
        var found: [(HostModel, Agent)] = []
        let normSpec = spec.lowercased().filter { $0.isLetter || $0.isNumber }
        for host in orderedHosts {
            guard hostMatches(host, computer: computer) else { continue }
            for agent in host.agents {
                if agent.id == spec || agent.name.caseInsensitiveCompare(spec) == .orderedSame {
                    found.append((host, agent))
                }
            }
        }
        if found.isEmpty && !normSpec.isEmpty {
            for host in orderedHosts {
                guard hostMatches(host, computer: computer) else { continue }
                for agent in host.agents {
                    let normName = agent.name.lowercased().filter { $0.isLetter || $0.isNumber }
                    let normDir = URL(fileURLWithPath: agent.directory).lastPathComponent.lowercased().filter { $0.isLetter || $0.isNumber }
                    if normName == normSpec || normDir == normSpec || normName.contains(normSpec) {
                        found.append((host, agent))
                    }
                }
            }
        }
        if found.isEmpty {
            let suffix = computer.isEmpty ? "" : " on \(computer)"
            reply(["ok": false, "error": .string("No agent called \"\(spec)\"\(suffix).")])
            return
        }
        if found.count > 1 {
            let list = found.map { "\($0.1.name) on \($0.0.name) (\($0.1.id))" }.joined(separator: ", ")
            reply(["ok": false, "error": .string("Several agents are called \"\(spec)\": \(list). Use the id or computer.")])
            return
        }
        let (host, target) = found[0]
        guard host.state == .connected else {
            reply(["ok": false, "error": .string("\(target.name) is on \(host.name), which isn't connected.")])
            return
        }
        let crewdId = host.connection.welcome?.id ?? ""
        let targetMeta: JSON = [
            "host": .string(crewdId),
            "computer": .string(host.name),
            "session": .string(target.id),
            "agent": .string(target.name),
        ]

        switch action {
        case "peek":
            let lines = max(1, min(200, Int(request["lines"].number ?? 60)))
            let includeHistory = request["history"].bool ?? false
            host.connection.peekDetail(target.id, lines: lines, history: includeHistory) { peekLines, history in
                MainActor.assumeIsolated {
                    guard let peekLines else {
                        reply(["ok": false, "error": "Lost connection while reading the screen."])
                        return
                    }
                    var out: [String: JSON] = [
                        "ok": true,
                        "lines": .array(peekLines.map { .string($0) }),
                        "id": .string(target.id),
                        "name": .string(target.name),
                        "host": .string(crewdId),
                        "computer": .string(host.name),
                        "running": .bool(target.running),
                        "busy": .bool(target.busy),
                        "phase": .string(target.phase.rawValue),
                        "activity": .string(target.activity),
                        "observation": target.observation,
                    ]
                    if let history { out["history"] = history }
                    reply(.object(out))
                }
            }
        case "answer":
            let reqId = (request["request"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let choice = (request["choice"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !reqId.isEmpty, !choice.isEmpty else {
                reply(["ok": false, "error": "Both request and choice are required."])
                return
            }
            host.connection.answer(target.id, requestID: reqId, choice: choice) { ok in
                MainActor.assumeIsolated {
                    if ok {
                        reply(["ok": true, "id": .string(target.id), "name": .string(target.name),
                               "host": .string(crewdId), "computer": .string(host.name)])
                    } else {
                        reply(["ok": false, "error": "That prompt is no longer waiting or the choice didn't match."])
                    }
                }
            }
        case "close":
            if target.running && !confirmed {
                reply([
                    "ok": true,
                    "needsApproval": true,
                    "reason": "running",
                    "summary": .string("Close running agent \(target.name) on \(host.name)"),
                    "target": targetMeta,
                ])
                return
            }
            host.connection.close(target.id)
            reply(["ok": true, "id": .string(target.id), "name": .string(target.name),
                   "host": .string(crewdId), "computer": .string(host.name)])
        case "restart":
            if target.busy && !confirmed {
                reply([
                    "ok": true,
                    "needsApproval": true,
                    "reason": "busy",
                    "summary": .string("Restart busy agent \(target.name) on \(host.name)"),
                    "target": targetMeta,
                ])
                return
            }
            host.connection.restart(target.id)
            reply(["ok": true, "id": .string(target.id), "name": .string(target.name),
                   "host": .string(crewdId), "computer": .string(host.name)])
        case "rename":
            let newName = (request["name"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !newName.isEmpty else {
                reply(["ok": false, "error": "New name can't be empty."])
                return
            }
            host.connection.rename(target.id, to: newName)
            reply(["ok": true, "id": .string(target.id), "name": .string(newName),
                   "host": .string(crewdId), "computer": .string(host.name)])
        case "focus":
            path = [.agent(AgentRef(computer: host.computer.id, agent: target.id))]
            reply(["ok": true, "id": .string(target.id), "name": .string(target.name),
                   "host": .string(crewdId), "computer": .string(host.name)])
        default:
            reply(["ok": false, "error": .string("Unknown fleet action \"\(action)\".")])
        }
    }
}
