import CrewKit
import Foundation
import Observation

/// The Supervisor's stream on this phone: a copy of the one the primary
/// computer's crewd keeps (docs/protocol.md), so the phone shows the same
/// conversation, agent news and decisions as every window. Kept on disk for
/// when the primary can't be reached; what's said meanwhile is sent when
/// it's back.
@MainActor
@Observable
final class StreamModel {
    enum Where: Equatable {
        case connected
        case offline
        /// Its crewd is too old to keep history.
        case old
    }

    private(set) var stream = SupervisorStream()
    var entries: [JSON] { stream.entries }

    /// True while a message posted from this phone is still in the local outbox
    /// waiting for the primary computer's `crewd` to confirm receipt.
    func isPendingConfirmation(key: String?) -> Bool {
        guard let key, !key.isEmpty else { return false }
        return stream.outbox.contains { $0["key"].string == key }
    }

    /// The conversation changed: for the Supervisor to carry on from.
    @ObservationIgnored var onChange: (() -> Void)?

    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private let config: ConfigModel
    @ObservationIgnored private var keptFor: String
    @ObservationIgnored private let device: String
    @ObservationIgnored private var saving: Task<Void, Never>?
    @ObservationIgnored private var lastPhases: [String: String] = [:]
    @ObservationIgnored private var workingSince: [String: Double] = [:]
    @ObservationIgnored private var connectedAt: [String: Double] = [:]
    @ObservationIgnored private var blockedTasks: [String: Task<Void, Never>] = [:]
    private struct PendingReply {
        let progress: ((String) -> Void)?
        let reply: ((String) -> Void)?
    }
    @ObservationIgnored private var pendingReplies: [String: PendingReply] = [:]

    init(app: AppModel, config: ConfigModel) {
        self.app = app
        self.config = config
        let defaults = UserDefaults.standard
        if let device = defaults.string(forKey: "supervisorDevice") {
            self.device = device
        } else {
            device = String(UUID().uuidString.prefix(8)).lowercased()
            defaults.set(device, forKey: "supervisorDevice")
        }
        keptFor = ""
        keptFor = primaryID
        if let data = try? Data(contentsOf: Self.cacheURL), let saved = SupervisorStream.decoded(data, primary: keptFor) {
            stream = saved
        }
        app.onStream = { [weak self] computer, entries, reset, seen in
            self?.arrived(from: computer, entries, reset: reset, seen: seen)
        }
        app.onFleetChanged = { [weak self] in
            self?.syncSupervisorConfig()
            self?.noteFleetChanges()
        }
    }

    // MARK: Where it's kept

    /// The computer that keeps it: the one chosen, else the first.
    var primaryID: String {
        let chosen = config.supervisorPrimary
        if !chosen.isEmpty { return chosen }
        return app.computers.first?.id ?? ""
    }

    var primary: HostModel? { app.host(primaryID) }

    var computerName: String { primary?.name ?? "a computer that isn't in your list" }

    var place: Where {
        guard let primary, primary.state == .connected else { return .offline }
        return primary.connection.welcome?.supportsStream == true ? .connected : .old
    }

    var primarySupportsSupervisor: Bool {
        guard let primary, primary.state == .connected else { return false }
        return primary.connection.welcome?.supportsSupervisor == true
    }

    var primarySupportsUploadImage: Bool {
        guard let primary, primary.state == .connected else { return false }
        return primary.connection.welcome?.supportsUploadImage == true
    }

    var primarySupportsUploadMedia: Bool {
        guard let primary, primary.state == .connected else { return false }
        return primary.connection.welcome?.supportsUploadMedia == true
    }

    func uploadSupervisorImage(data: Data, ext: String) async throws -> String {
        checkPrimary()
        guard let primary else {
            throw HostModel.ImageUploadError(message: "No primary computer is configured for the Supervisor.")
        }
        return try await primary.uploadImage(data: data, ext: ext)
    }

    func uploadSupervisorMedia(
        _ item: PendingImageAttachment,
        onProgress: (@MainActor (Double) -> Void)? = nil
    ) async throws -> String {
        checkPrimary()
        guard let primary else {
            throw HostModel.ImageUploadError(message: "No primary computer is configured for the Supervisor.")
        }
        return try await primary.uploadMedia(item, pasteToAgent: nil, onProgress: onProgress)
    }

    var supervisorState: String {
        guard let primary, primary.state == .connected else { return "offline" }
        guard primary.connection.welcome?.supportsSupervisor == true else { return "old" }
        return primary.supervisorState.isEmpty ? "idle" : primary.supervisorState
    }

    var supervisorError: String {
        guard let primary, primary.state == .connected else { return "" }
        return primary.supervisorError
    }

    /// Sends `supervisor_config` to every connected host that supports the headless Supervisor.
    func syncSupervisorConfig() {
        let primaryHost = primary
        let agent = config.supervisorAgent
        let model = config.supervisorModel
        for host in app.orderedHosts where host.state == .connected && host.connection.welcome?.supportsSupervisor == true {
            host.connection.configureSupervisor(primary: host.computer.id == primaryHost?.computer.id,
                                                agent: agent, model: model)
        }
    }

    /// Another computer keeps it now: start from what that one has.
    func checkPrimary() {
        let now = primaryID
        if now != keptFor {
            keptFor = now
            stream.reset()
            changed()
            if place == .connected { primary?.connection.getStream() }
        }
        syncSupervisorConfig()
    }

    // MARK: Posting and receiving

    func post(_ entry: [String: JSON]) {
        checkPrimary()
        guard let posted = stream.post(entry, device: device) else { return }
        changed()
        if place == .connected {
            primary?.connection.postToStream([posted])
            scheduleOutboxVerification(key: posted["key"].string ?? "")
        }
    }

    /// If an outbox post isn't confirmed by the primary computer within 6 seconds
    /// while we think we're connected, probe/reconnect the primary host so a
    /// half-open cellular socket recovers and flushes the outbox automatically.
    private func scheduleOutboxVerification(key: String) {
        guard !key.isEmpty else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard let self, self.isPendingConfirmation(key: key) else { return }
            self.primary?.handleNetworkAvailable()
        }
    }

    /// A line of the conversation, said here.
    func post(_ line: VoiceLine) {
        post(["kind": .string(line.kind), "text": .string(line.text), "at": .number(line.at)])
    }

    /// Posts a user message (with optional uploaded image attachments) to the
    /// primary stream, invoking `progress` on streaming updates
    /// (`status == "streaming"`) and `reply` once the headless Supervisor posts
    /// its final reply (`status == "done" | "error"`).
    func askSupervisor(_ text: String,
                       images: [(path: String, mime: String)] = [],
                       progress: ((String) -> Void)? = nil,
                       reply: ((String) -> Void)? = nil) {
        checkPrimary()
        var entry: [String: JSON] = ["kind": "you", "text": .string(text)]
        if !images.isEmpty {
            entry["images"] = .array(images.map {
                ["path": .string($0.path), "mime": .string($0.mime)]
            })
        }
        guard let posted = stream.post(entry, device: device) else {
            reply?("Couldn't send message to the Supervisor.")
            return
        }
        if (progress != nil || reply != nil), let key = posted["key"].string, !key.isEmpty {
            pendingReplies[key] = PendingReply(progress: progress, reply: reply)
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(180))
                guard let self, let cb = self.pendingReplies.removeValue(forKey: key) else { return }
                cb.reply?("The Supervisor didn't reply in time.")
            }
        }
        changed()
        if place == .connected {
            primary?.connection.postToStream([posted])
            scheduleOutboxVerification(key: posted["key"].string ?? "")
        }
    }

    private func arrived(from computer: String, _ entries: [JSON], reset: Bool, seen: [String]) {
        checkPrimary()
        guard computer == keptFor else { return }
        let changedAny = stream.arrived(entries, reset: reset, seen: seen)
        for entry in entries {
            let replyTo = entry["replyTo"].string ?? ""
            let status = entry["status"].string ?? ""
            if !replyTo.isEmpty {
                if status == "done" || status == "error",
                   let cb = pendingReplies.removeValue(forKey: replyTo) {
                    cb.reply?(entry["text"].string ?? "")
                } else if status == "streaming",
                          let cb = pendingReplies[replyTo] {
                    cb.progress?(entry["text"].string ?? "")
                }
            }
        }
        // Back: what was said meanwhile goes now.
        if reset, !stream.outbox.isEmpty, place == .connected {
            primary?.connection.postToStream(stream.outbox)
        }
        if changedAny || reset { changed() }
    }

    func clear() {
        stream.reset()
        changed()
        if place == .connected { primary?.connection.clearStream() }
    }

    private func changed() {
        onChange?()
        saving?.cancel()
        let data = stream.encoded(primary: keptFor)
        saving = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            try? FileManager.default.createDirectory(at: Self.cacheURL.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? data.write(to: Self.cacheURL, options: [.atomic, .completeFileProtection])
        }
    }

    private static var cacheURL: URL {
        URL.applicationSupportDirectory.appending(path: "crew/supervisor-stream.json")
    }

    // MARK: Decisions

    /// The computer an item is on, by its crewd's id.
    private func host(crewd: String) -> HostModel? {
        app.orderedHosts.first { $0.connection.welcome?.id == crewd && $0.state == .connected }
    }

    func canAnswer(_ item: JSON) -> Bool { host(crewd: item["host"].string ?? "") != nil }

    /// Answers an agent's question with one of its own choices.
    func answer(_ decision: JSON, choice: JSON) {
        let item = decision["item"]
        guard let host = host(crewd: item["host"].string ?? "") else { return }
        host.connection.answer(item["session"].string ?? "", requestID: item["request"].string ?? "",
                               choice: choice["choice"].string ?? "") { [weak self] ok in
            MainActor.assumeIsolated {
                guard ok, let self, var ended = decision.object else { return }
                ended["state"] = "answered"
                ended["detail"] = choice["label"]
                ended["ended"] = .number((Date().timeIntervalSince1970 * 1000).rounded())
                ended["rank"] = 2
                self.post(ended)
            }
        }
    }

    /// Sends a message one agent wrote to another, or declines it.
    func approve(_ decision: JSON, ok: Bool) {
        let item = decision["item"]
        guard let host = host(crewd: item["host"].string ?? ""), var entry = decision.object else { return }
        host.connection.approveMessage(item["id"].string ?? "", ok: ok)
        if ok {
            // Sent once its agent is free; the computers' windows say when.
            entry["state"] = "queued"
        } else {
            entry["state"] = decision["state"] == "queued" ? "cancelled" : "declined"
            entry["ended"] = .number((Date().timeIntervalSince1970 * 1000).rounded())
            entry["rank"] = 2
        }
        post(entry)
    }

    /// Approves or declines a destructive action proposed by the Supervisor.
    func approveAction(_ decision: JSON, ok: Bool) {
        let item = decision["item"]
        let host = host(crewd: item["host"].string ?? "") ?? primary
        guard let host, host.state == .connected else { return }
        host.connection.approveAction(item["id"].string ?? "", ok: ok)
    }

    func show(_ item: JSON) {
        guard let host = host(crewd: item["host"].string ?? "") else { return }
        app.path = [.agent(AgentRef(computer: host.computer.id, agent: item["session"].string ?? ""))]
    }

    // MARK: Agent Events & Decisions from Phone

    private func noteFleetChanges() {
        let now = (Date().timeIntervalSince1970 * 1000).rounded()
        for host in app.orderedHosts {
            let crewd = host.connection.welcome?.id ?? ""
            if host.state == .connected {
                if connectedAt[host.computer.id] == nil { connectedAt[host.computer.id] = now }
            } else {
                connectedAt.removeValue(forKey: host.computer.id)
            }
            guard host.state == .connected, !crewd.isEmpty else { continue }
            for agent in host.agents {
                notePhase(host: host, crewd: crewd, agent: agent, now: now)
            }
        }
        syncDecisions(now: now)
    }

    private func notePhase(host: HostModel, crewd: String, agent: Agent, now: Double) {
        let key = "\(host.computer.id)/\(agent.id)"
        let phase = agent.phase.rawValue
        let prev = lastPhases[key]
        lastPhases[key] = phase
        let started = workingSince[key] ?? 0
        if phase == "working" && prev != "working" {
            workingSince[key] = now
        } else if phase != "working" {
            workingSince.removeValue(forKey: key)
        }
        guard let prev, prev != phase, prev != "offline", phase != "offline" else { return }
        let base: [String: JSON] = [
            "kind": "event",
            "host": .string(crewd),
            "computer": .string(host.name),
            "session": .string(agent.id),
            "agent": .string(agent.name),
        ]
        func postNews(_ event: String, detail: String) {
            var entry = base
            entry["event"] = .string(event)
            entry["detail"] = .string(detail)
            entry["once"] = .string("\(crewd)/\(agent.id)/\(event)")
            post(entry)
        }
        if phase == "failed" {
            postNews("failed", detail: agent.message)
        } else if prev == "working" && (phase == "idle" || phase == "unread")
            && (agent.activity == "done" || (started > 0 && now - started >= 15000)) {
            postNews("finished", detail: agent.title)
        } else if phase == "blocked" {
            blockedTasks[key]?.cancel()
            blockedTasks[key] = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled, let self,
                      let currentHost = self.app.host(host.computer.id),
                      let currentAgent = currentHost.agent(agent.id),
                      currentAgent.phase == .blocked else { return }
                let req = currentAgent.observation["request"]
                if !(req["id"].string ?? "").isEmpty && !req["choices"].array.isEmpty { return }
                postNews("needsYou", detail: currentAgent.message)
            }
        }
    }

    private func syncDecisions(now: Double) {
        var live: [String: JSON] = [:]
        var order: [String] = []
        for host in app.orderedHosts {
            guard host.state == .connected, let crewd = host.connection.welcome?.id, !crewd.isEmpty else { continue }
            for msg in host.messages {
                let id = msg["id"].string ?? ""
                guard !id.isEmpty else { continue }
                let from = msg["from"]
                let item: JSON = [
                    "kind": "message",
                    "host": .string(crewd),
                    "computer": .string(host.name),
                    "id": .string(id),
                    "from": .string(from["name"].string ?? ""),
                    "fromComputer": .string(from["computer"].string ?? ""),
                    "to": .string(msg["to"]["name"].string ?? ""),
                    "text": .string(msg["text"].string ?? ""),
                    "reason": .string(msg["reason"].string ?? ""),
                    "queued": .bool(msg["approved"].bool ?? false),
                ]
                let key = "m/\(crewd)/\(id)"
                live[key] = item
                order.append(key)
            }
            for agent in host.agents where agent.running && agent.kind != "auth" {
                let req = agent.observation["request"]
                let reqId = req["id"].string ?? ""
                let choices = req["choices"].array
                guard !reqId.isEmpty, !choices.isEmpty else { continue }
                let item: JSON = [
                    "kind": "question",
                    "host": .string(crewd),
                    "computer": .string(host.name),
                    "session": .string(agent.id),
                    "agent": .string(agent.name),
                    "request": .string(reqId),
                    "question": .string(req["question"].string ?? ""),
                    "choices": .array(choices),
                ]
                let key = "q/\(crewd)/\(agent.id)/\(reqId)"
                live[key] = item
                order.append(key)
            }
        }

        var posted: Set<String> = []
        var updates: [[String: JSON]] = []
        for entry in stream.entries {
            guard entry["kind"] == "decision" else { continue }
            let itemKind = entry["item"]["kind"].string ?? ""
            if itemKind == "action" { continue }
            let key = entry["key"].string ?? ""
            posted.insert(key)
            let state = entry["state"].string ?? ""
            guard state == "open" || state == "queued" else { continue }
            if let item = live[key] {
                let nextState = (item["queued"].bool ?? false) ? "queued" : "open"
                if nextState != state || item != entry["item"], var obj = entry.object {
                    obj["state"] = .string(nextState)
                    obj["item"] = item
                    obj["rank"] = 0
                    updates.append(obj)
                }
            } else if let host = host(crewd: entry["item"]["host"].string ?? ""),
                      let since = connectedAt[host.computer.id], now - since >= 3000,
                      var obj = entry.object {
                let isMsg = itemKind == "message"
                obj["state"] = .string(isMsg && state == "queued" ? "delivered" : "closed")
                obj["ended"] = .number(now)
                obj["rank"] = 1
                updates.append(obj)
            }
        }
        for update in updates { post(update) }
        for key in order where !posted.contains(key) {
            guard let item = live[key] else { continue }
            let queued = item["queued"].bool ?? false
            post([
                "kind": "decision",
                "key": .string(key),
                "item": item,
                "rank": 0,
                "state": .string(queued ? "queued" : "open"),
            ])
        }
    }
}
