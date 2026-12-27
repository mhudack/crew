import Foundation

/// A connection to one computer's crewd: its agents, and the terminals being
/// watched. It does what the window's Host and Session do (src/host.cpp,
/// src/session.cpp), without Qt.
///
/// Use it only on `queue` (the main queue unless told otherwise): its
/// callbacks come there too.
public final class Connection {
    public enum State: Equatable, Sendable {
        case disconnected
        case connecting
        case connected
        /// crewd there speaks another version of the protocol.
        case incompatible(version: Int)
        /// It went away, or couldn't be reached; `reason` is what ssh or
        /// crewd said, when anything.
        case failed(reason: String?)
    }

    public let queue: DispatchQueue
    public private(set) var state: State = .disconnected
    public private(set) var welcome: Welcome?
    /// When the last inbound frame arrived on the current connection.
    public private(set) var lastActivityAt: Date?
    /// Every agent, in the order the user put them in.
    public private(set) var agents: [Agent] = []
    /// True once at least one `sessions` frame has arrived from crewd.
    public private(set) var hasReceivedSessions = false
    /// Folders agents were last started in, newest first.
    public private(set) var recent: [String] = []
    /// The terminals attached, by agent id.
    public private(set) var screens: [String: Screen] = [:]
    /// Pending or queued agent-to-agent messages reported by this crewd.
    public private(set) var messages: [JSON] = []
    /// Live status of the headless Supervisor agent running on this crewd.
    public private(set) var supervisorStatus: JSON = [:]
    /// Watched structured transcripts, by agent id.
    public private(set) var transcripts: [String: TranscriptState] = [:]

    /// The state, the agents or recent changed.
    public var onChange: (() -> Void)?
    /// The list of pending agent messages changed.
    public var onMessages: (() -> Void)?
    /// The headless Supervisor status on this crewd changed.
    public var onSupervisorStatus: ((_ status: JSON) -> Void)?
    /// A terminal's screen changed.
    public var onScreen: ((_ id: String) -> Void)?
    /// An agent's structured transcript changed.
    public var onTranscript: ((_ id: String) -> Void)?
    public var onBell: ((_ id: String) -> Void)?
    /// A push notification broadcast by this crewd (`crewd --notify` or Supervisor MCP).
    public var onNotification: ((_ notification: CrewNotification) -> Void)?
    /// Handles a relayed `crewd --config` request from an agent on this computer.
    /// Set before `connect()` so `hello` advertises `config: true`.
    public var onConfigRequest: ((_ request: JSON) -> JSON)?
    /// Handles a relayed `crewd --agents` snapshot request from an agent on this computer.
    /// Set before `connect()` so `hello` advertises `fleet: true`.
    public var onFleetRequest: (() -> JSON)?
    /// Called when crewd toggles fleet event streaming on or off (`fleet_watch`),
    /// and with `false` if the connection closes while active.
    public var onFleetWatch: ((_ active: Bool) -> Void)?
    public private(set) var isFleetWatchActive = false
    /// Handles a relayed `crewd --send` request from an agent on this computer.
    /// Set before `connect()` so `hello` advertises `messages: true`.
    public var onAgentSendRequest: ((_ request: JSON, _ reply: @escaping (JSON) -> Void) -> Void)?
    /// Handles a relayed fleet action request (`fleet_action_req`).
    /// Set before `connect()` so `hello` advertises `actions: true`.
    public var onFleetActionRequest: ((_ request: JSON, _ reply: @escaping (JSON) -> Void) -> Void)?
    /// Entries of the Supervisor's stream this crewd keeps: all of it when
    /// `reset`, else what changed; `seen` are keys of posts it already had.
    /// Set before `connect()` so `hello` asks for it.
    public var onStream: ((_ entries: [JSON], _ reset: Bool, _ seen: [String]) -> Void)?

    private let makeTransport: () -> Transport
    private var transport: Transport?
    private var generation = 0
    private var decoder = FrameDecoder()
    private var nextRequest: Int64 = 1
    private var replies: [Int64: (CBOR) -> Void] = [:]
    /// The size each attached terminal was asked for.
    private var wanted: [String: (rows: Int, columns: Int)] = [:]
    /// Agents whose structured transcript is watched, mapped to requested item limit.
    private var watchedTranscripts: [String: Int] = [:]
    private var viewing: String?

    public init(queue: DispatchQueue = .main, transport: @escaping () -> Transport) {
        self.queue = queue
        makeTransport = transport
    }

    public var isConnected: Bool { state == .connected }

    public func agent(_ id: String) -> Agent? { agents.first { $0.id == id } }

    /// Shows `path` with `~` for the home folder there.
    public func displayPath(_ path: String) -> String {
        guard let home = welcome?.home, !home.isEmpty, home != "/" else { return path }
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    // MARK: Connecting

    /// Connects, or connects again. Attached terminals are attached again
    /// once it's connected.
    public func connect() {
        dropTransport()
        generation += 1
        let current = generation
        decoder = FrameDecoder()
        hasReceivedSessions = false
        setState(.connecting)
        let transport = makeTransport()
        self.transport = transport
        let queue = self.queue
        transport.start(
            onReceive: { [weak self] bytes in
                queue.async { [weak self] in self?.received(bytes, generation: current) }
            },
            onClose: { [weak self] reason in
                queue.async { [weak self] in self?.closed(reason, generation: current) }
            })
        var hello: [String: CBOR] = ["t": "hello", "v": CBOR(protocolVersion)]
        if onConfigRequest != nil {
            hello["config"] = .bool(true)
        }
        if onFleetRequest != nil || onFleetWatch != nil {
            hello["fleet"] = .bool(true)
        }
        if onAgentSendRequest != nil {
            hello["messages"] = .bool(true)
        }
        if onFleetActionRequest != nil {
            hello["actions"] = .bool(true)
        }
        if onStream != nil {
            hello["stream"] = .bool(true)
        }
        transport.send(Frame.encode(.map(hello)))
    }

    public func disconnect() {
        dropTransport()
        generation += 1
        lastActivityAt = nil
        failReplies()
        if isFleetWatchActive {
            isFleetWatchActive = false
            onFleetWatch?(false)
        }
        if !messages.isEmpty {
            messages = []
            onMessages?()
        }
        setState(.disconnected)
    }

    private func dropTransport() {
        transport?.close()
        transport = nil
    }

    private func setState(_ state: State) {
        guard state != self.state else { return }
        self.state = state
        onChange?()
    }

    private func closed(_ reason: String?, generation: Int) {
        guard generation == self.generation else { return }
        // Nothing more from this transport counts.
        self.generation += 1
        transport = nil
        lastActivityAt = nil
        failReplies()
        if isFleetWatchActive {
            isFleetWatchActive = false
            onFleetWatch?(false)
        }
        if !messages.isEmpty {
            messages = []
            onMessages?()
        }
        if case .incompatible = state { return }
        setState(.failed(reason: reason))
    }

    private func failReplies() {
        let waiting = replies
        replies.removeAll()
        for (_, reply) in waiting { reply(.null) }
    }

    private func send(_ message: CBOR) {
        guard let transport, state == .connected || message["t"] == "hello" else { return }
        transport.send(Frame.encode(message))
    }

    private func request(_ message: CBOR, reply: @escaping (CBOR) -> Void) {
        guard state == .connected, case .map(var map) = message else {
            reply(.null)
            return
        }
        let r = nextRequest
        nextRequest += 1
        map["r"] = .int(r)
        replies[r] = reply
        send(.map(map))
    }

    // MARK: Receiving

    private func received(_ bytes: [UInt8], generation: Int) {
        guard generation == self.generation else { return }
        lastActivityAt = Date()
        let messages: [CBOR]
        do {
            messages = try decoder.push(bytes)
        } catch {
            dropTransport()
            closed("What came back isn't crewd's language.", generation: generation)
            return
        }
        var dirtyScreens: [String] = []
        var seenDirty: Set<String> = []
        for message in messages {
            guard generation == self.generation else { return }
            handle(message, dirtyScreens: &dirtyScreens, seenDirty: &seenDirty)
        }
        for id in dirtyScreens {
            guard generation == self.generation else { return }
            onScreen?(id)
        }
    }

    private func handle(_ message: CBOR, dirtyScreens: inout [String], seenDirty: inout Set<String>) {
        switch message["t"].string {
        case "welcome":
            welcome = Welcome(message)
            setState(.connected)
            // Back after a reconnect: watch what was watched.
            if let viewing { send(["t": "view", "id": CBOR(viewing)]) }
            for (id, size) in wanted {
                send(["t": "attach", "id": CBOR(id), "rows": CBOR(size.rows), "cols": CBOR(size.columns)])
            }
            if welcome?.supportsTranscript == true {
                for (id, limit) in watchedTranscripts {
                    send(["t": "transcript_watch", "id": CBOR(id), "limit": CBOR(limit)])
                }
            }
        case "incompatible":
            setState(.incompatible(version: message["v"].intValue))
            dropTransport()
        case "sessions":
            agents = message["list"].array.map(Agent.init)
            hasReceivedSessions = true
            recent = message["recent"].array.map(\.string)
            let ids = Set(agents.map(\.id))
            for id in screens.keys where !ids.contains(id) {
                screens[id] = nil
                wanted[id] = nil
            }
            for id in transcripts.keys where !ids.contains(id) {
                transcripts[id] = nil
                watchedTranscripts[id] = nil
            }
            onChange?()
        case "meta":
            let agent = Agent(message)
            if let index = agents.firstIndex(where: { $0.id == agent.id }) {
                agents[index] = agent
                onChange?()
            }
        case "snapshot":
            let id = message["id"].string
            guard wanted[id] != nil else { return }
            let screen = screens[id] ?? Screen()
            screens[id] = screen
            screen.apply(snapshot: message)
            if seenDirty.insert(id).inserted { dirtyScreens.append(id) }
        case "update":
            let id = message["id"].string
            guard let screen = screens[id] else { return }
            if !screen.apply(update: message), let size = wanted[id] {
                send(["t": "attach", "id": CBOR(id), "rows": CBOR(size.rows), "cols": CBOR(size.columns)])
            }
            if seenDirty.insert(id).inserted { dirtyScreens.append(id) }
        case "bell":
            onBell?(message["id"].string)
        case "notify":
            onNotification?(CrewNotification(message))
        case "transcript_snapshot":
            let id = message["id"].string
            guard watchedTranscripts[id] != nil else { return }
            var state = transcripts[id] ?? TranscriptState()
            state.applySnapshot(message)
            transcripts[id] = state
            onTranscript?(id)
        case "transcript_append":
            let id = message["id"].string
            guard watchedTranscripts[id] != nil else { return }
            var state = transcripts[id] ?? TranscriptState()
            state.applyAppend(message)
            transcripts[id] = state
            onTranscript?(id)
        case "reply":
            if let r = message["r"].int, let reply = replies.removeValue(forKey: r) {
                reply(message)
            }
        case "config_req":
            if let handler = onConfigRequest {
                let res = handler(message.json)
                var map = (CBOR(json: res).mapValue ?? [:])
                map["t"] = .text("config_res")
                map["r"] = message["r"]
                send(.map(map))
            }
        case "fleet_req":
            if let handler = onFleetRequest {
                let res = handler()
                var map = (CBOR(json: res).mapValue ?? [:])
                map["t"] = .text("fleet_res")
                map["r"] = message["r"]
                map["ok"] = .bool(true)
                send(.map(map))
            }
        case "stream":
            onStream?(message["list"].array.map(\.json), message["reset"].bool, message["seen"].array.map(\.string))
        case "messages":
            messages = message["list"].array.map(\.json)
            onMessages?()
        case "supervisor_status":
            supervisorStatus = message.json
            onSupervisorStatus?(supervisorStatus)
        case "agent_send_req":
            if let handler = onAgentSendRequest {
                let reqID = message["r"]
                handler(message.json) { [weak self] res in
                    guard let self else { return }
                    var map = (CBOR(json: res).mapValue ?? [:])
                    map["t"] = .text("agent_send_res")
                    map["r"] = reqID
                    self.send(.map(map))
                }
            }
        case "fleet_action_req":
            if let handler = onFleetActionRequest {
                let reqID = message["r"]
                handler(message.json) { [weak self] res in
                    guard let self else { return }
                    var map = (CBOR(json: res).mapValue ?? [:])
                    map["t"] = .text("fleet_action_res")
                    map["r"] = reqID
                    self.send(.map(map))
                }
            }
        case "fleet_watch":
            let active = message["active"].bool
            isFleetWatchActive = active
            onFleetWatch?(active)
        default:
            break
        }
    }

    // MARK: Agents

    /// Makes an agent; it starts when first attached. `directory` may use
    /// `~`; empty is the home folder.
    public func create(agent: String, directory: String, name: String = "", skipPermissions: Bool = false,
                       completion: @escaping (Result<String, CreateProblem>) -> Void) {
        request(["t": "create", "agent": CBOR(agent), "dir": CBOR(directory), "name": CBOR(name), "skip": CBOR(skipPermissions)]) { reply in
            if case .text(let id) = reply["id"] {
                completion(.success(id))
            } else if reply.contains("problem") {
                completion(.failure(CreateProblem(code: reply["problem"]["code"].string, argument: reply["problem"]["arg"].string)))
            } else {
                completion(.failure(CreateProblem(code: "unreachable", argument: "")))
            }
        }
    }

    /// The folders a partly typed path could go on to.
    public func complete(_ partial: String, completion: @escaping ([String]) -> Void) {
        request(["t": "complete", "partial": CBOR(partial)]) { reply in
            completion(reply["list"].array.map(\.string))
        }
    }

    /// Reads the last `lines` non-blank lines across scrollback + screen without
    /// attaching, resizing, or starting the agent.
    public func peek(_ id: String, lines: Int = 120, history: Bool = false, completion: @escaping ([String]?) -> Void) {
        let clamped = max(1, min(200, lines))
        var msg: [String: CBOR] = ["t": "peek", "id": CBOR(id), "lines": CBOR(clamped)]
        if history { msg["history"] = .bool(true) }
        request(.map(msg)) { reply in
            if reply["lines"].array.isEmpty && !reply.contains("lines") {
                completion(nil)
            } else {
                completion(reply["lines"].array.map(\.string))
            }
        }
    }

    /// Reads the last `lines` non-blank lines plus optional observer history.
    public func peekDetail(_ id: String, lines: Int = 60, history: Bool = false,
                           completion: @escaping (_ lines: [String]?, _ history: JSON?) -> Void) {
        let clamped = max(1, min(200, lines))
        var msg: [String: CBOR] = ["t": "peek", "id": CBOR(id), "lines": CBOR(clamped)]
        if history { msg["history"] = .bool(true) }
        request(.map(msg)) { reply in
            if reply["lines"].array.isEmpty && !reply.contains("lines") {
                completion(nil, nil)
            } else {
                let hist: JSON? = reply.contains("history") ? reply["history"].json : nil
                completion(reply["lines"].array.map(\.string), hist)
            }
        }
    }

    /// Delivers a relayed agent/supervisor message to an agent on this crewd.
    public func agentMessage(from: JSON, to: String, text: String, completion: @escaping (JSON) -> Void) {
        request(["t": "agent_message", "from": CBOR(json: from), "to": CBOR(to), "text": CBOR(text)]) { reply in
            if reply == .null {
                completion(["ok": false, "error": "Lost the connection. The message may not have been sent."])
            } else {
                completion(reply.json)
            }
        }
    }

    public func answer(_ id: String, requestID: String, choice: String, text: String? = nil,
                       completion: @escaping (Bool) -> Void) {
        guard !requestID.isEmpty else { return completion(false) }
        var msg: [String: CBOR] = [
            "t": "answer",
            "id": CBOR(id),
            "request": CBOR(requestID),
            "choice": CBOR(choice),
        ]
        if let text, !text.isEmpty {
            msg["text"] = CBOR(text)
        }
        request(.map(msg)) {
            completion($0["ok"].bool)
        }
    }

    public func close(_ id: String) { send(["t": "close", "id": CBOR(id)]) }

    // MARK: The Supervisor's stream (docs/protocol.md)

    public func postToStream(_ entries: [JSON]) {
        send(["t": "stream_post", "entries": .array(entries.map(CBOR.init(json:)))])
    }
    public func getStream() { send(["t": "stream_get"]) }
    public func clearStream() { send(["t": "stream_clear"]) }
    /// Configures whether this crewd runs the headless Supervisor and with which CLI/model.
    public func configureSupervisor(primary: Bool, agent: String, model: String) {
        send(["t": "supervisor_config", "primary": .bool(primary), "agent": CBOR(agent), "model": CBOR(model)])
    }
    /// Sends, or declines, a message one agent wrote to another.
    public func approveMessage(_ id: String, ok: Bool) {
        send(["t": "approve_message", "id": CBOR(id), "ok": .bool(ok)])
    }
    /// Approves or declines a destructive action proposed by the Supervisor.
    public func approveAction(_ id: String, ok: Bool) {
        send(["t": "approve_action", "id": CBOR(id), "ok": .bool(ok)])
    }
    public func restart(_ id: String) { send(["t": "restart", "id": CBOR(id)]) }
    public func rename(_ id: String, to name: String) { send(["t": "rename", "id": CBOR(id), "name": CBOR(name)]) }
    public func move(_ id: String, to index: Int) { send(["t": "move", "id": CBOR(id), "to": CBOR(index)]) }

    /// Stops every agent there, and crewd.
    public func shutdown() { send(["t": "shutdown"]) }

    /// Broadcasts a push notification via crewd (reaches connected desktop/phone clients).
    public func notify(title: String, body: String, target: String = "all") {
        var msg: [String: CBOR] = ["t": "notify", "r": 0, "supervisor": .bool(true), "body": CBOR(body), "target": CBOR(target)]
        if !title.isEmpty { msg["title"] = CBOR(title) }
        send(.map(msg))
    }

    /// Pushes a full fleet agent snapshot to crewd while `fleet_watch` is active.
    public func sendFleetSnapshot(_ agents: [JSON]) {
        send(["t": "fleet_snapshot", "agents": CBOR(json: .array(agents))])
    }

    /// Pushes a single fleet state-change event (`added`, `state`, or `removed`) to crewd.
    public func sendFleetEvent(event: String, agent: JSON, prevState: String? = nil, prevPhase: String? = nil) {
        var map: [String: CBOR] = [
            "t": "fleet_event",
            "event": CBOR(event),
            "agent": CBOR(json: agent),
        ]
        if let prevState, !prevState.isEmpty { map["prev_state"] = CBOR(prevState) }
        if let prevPhase, !prevPhase.isEmpty { map["prev_phase"] = CBOR(prevPhase) }
        send(.map(map))
    }

    // MARK: Terminals

    /// Watches an agent's terminal, at this size; starts the agent if it
    /// hasn't started. Attaching again at another size resizes it.
    public func attach(_ id: String, rows: Int, columns: Int) {
        if let size = wanted[id] {
            guard size.rows != rows || size.columns != columns else { return }
            wanted[id] = (rows, columns)
            send(["t": "resize", "id": CBOR(id), "rows": CBOR(rows), "cols": CBOR(columns)])
            return
        }
        wanted[id] = (rows, columns)
        send(["t": "attach", "id": CBOR(id), "rows": CBOR(rows), "cols": CBOR(columns)])
    }

    public func detach(_ id: String) {
        guard wanted.removeValue(forKey: id) != nil else { return }
        screens[id] = nil
        send(["t": "detach", "id": CBOR(id)])
    }

    /// Subscribes to normalized structured transcript events for an agent.
    public func watchTranscript(_ id: String, limit: Int = 250) {
        let clamped = max(10, min(1000, limit))
        watchedTranscripts[id] = clamped
        if welcome?.supportsTranscript == true {
            send(["t": "transcript_watch", "id": CBOR(id), "limit": CBOR(clamped)])
        }
    }

    public func unwatchTranscript(_ id: String) {
        guard watchedTranscripts.removeValue(forKey: id) != nil else { return }
        transcripts[id] = nil
        if welcome?.supportsTranscript == true {
            send(["t": "transcript_unwatch", "id": CBOR(id)])
        }
    }

    /// The user is looking at this agent: clears its attention.
    public func view(_ id: String) {
        guard viewing != id else { return }
        viewing = id
        send(["t": "view", "id": CBOR(id)])
    }

    public func unview(_ id: String) {
        guard viewing == id else { return }
        viewing = nil
        send(["t": "unview", "id": CBOR(id)])
    }

    // MARK: Input

    private func input(_ id: String, _ key: String, _ value: CBOR) {
        // Someone else may have made the terminal their size; typing here
        // makes it this one's again, as the window does.
        if let size = wanted[id], let screen = screens[id], screen.hasContent,
           screen.rows != size.rows || screen.columns != size.columns {
            send(["t": "resize", "id": CBOR(id), "rows": CBOR(size.rows), "cols": CBOR(size.columns)])
        }
        send(["t": "input", "id": CBOR(id), key: value])
    }

    public func key(_ id: String, _ key: Key, _ modifiers: Modifiers = []) {
        input(id, "k", [CBOR(key.rawValue), CBOR(modifiers.rawValue)])
    }

    /// A function key, F1 to F12.
    public func functionKey(_ id: String, _ n: Int, _ modifiers: Modifiers = []) {
        input(id, "k", [CBOR(Key.function(n)), CBOR(modifiers.rawValue)])
    }

    public func character(_ id: String, _ scalar: Unicode.Scalar, _ modifiers: Modifiers = []) {
        input(id, "c", [.int(Int64(scalar.value)), CBOR(modifiers.rawValue)])
    }

    /// Text, as a paste; line breaks become Enter.
    public func paste(_ id: String, _ text: String) { input(id, "paste", CBOR(text)) }

    /// Uploads an image to the remote host and pastes its path into a running agent's terminal.
    public func pasteImage(_ id: String, data: Data, ext: String, completion: @escaping (String?, String?) -> Void) {
        request(["t": "pasteImage", "id": CBOR(id), "data": .bytes(Array(data)), "ext": CBOR(ext)]) { reply in
            if reply == .null {
                completion(nil, "Lost the connection while uploading the image.")
            } else {
                let err = reply["error"].string
                if !err.isEmpty {
                    completion(nil, err)
                } else {
                    let path = reply["path"].string
                    completion(path.isEmpty ? nil : path, path.isEmpty ? "Image upload failed." : nil)
                }
            }
        }
    }

    /// Uploads an image to the remote host without targeting a terminal (e.g. for the headless Supervisor).
    public func uploadImage(data: Data, ext: String, completion: @escaping (String?, String?) -> Void) {
        request(["t": "uploadImage", "data": .bytes(Array(data)), "ext": CBOR(ext)]) { reply in
            if reply == .null {
                completion(nil, "Lost the connection while uploading the image.")
            } else {
                let err = reply["error"].string
                if !err.isEmpty {
                    completion(nil, err)
                } else {
                    let path = reply["path"].string
                    completion(path.isEmpty ? nil : path, path.isEmpty ? "Image upload failed." : nil)
                }
            }
        }
    }

    /// Streams an image or video file from disk to the remote host in chunks
    /// (`uploadStart` → `uploadChunk` → `uploadFinish`), keeping memory bounded
    /// and reporting upload progress. When `agentID` is provided, crewd pastes
    /// the resulting remote path into that running agent on finish.
    public func uploadMedia(
        fileURL: URL,
        ext: String,
        pasteToAgent agentID: String? = nil,
        chunkSize: Int = 512 * 1024,
        progress: ((Double) -> Void)? = nil,
        completion: @escaping (String?, String?) -> Void
    ) {
        let maxBytes: UInt64 = 256 * 1024 * 1024
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let sizeNum = attrs[.size] as? NSNumber else {
            completion(nil, "Couldn't read the selected file.")
            return
        }
        let totalSize = sizeNum.uint64Value
        guard totalSize > 0 else {
            completion(nil, "The selected file is empty.")
            return
        }
        guard totalSize <= maxBytes else {
            completion(nil, "File exceeds the 256 MB upload limit.")
            return
        }
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: fileURL)
        } catch {
            completion(nil, "Couldn't open the selected file.")
            return
        }

        let effectiveChunk = max(16 * 1024, min(chunkSize, 4 * 1024 * 1024))
        var startMsg: [String: CBOR] = ["t": "uploadStart", "ext": CBOR(ext)]
        if let agentID, !agentID.isEmpty {
            startMsg["id"] = CBOR(agentID)
        }

        request(.map(startMsg)) { [weak self] startReply in
            guard let self else {
                try? handle.close()
                completion(nil, "Lost the connection while starting upload.")
                return
            }
            if startReply == .null {
                try? handle.close()
                completion(nil, "Lost the connection while starting upload.")
                return
            }
            let startErr = startReply["error"].string
            if !startErr.isEmpty {
                try? handle.close()
                completion(nil, startErr)
                return
            }
            let uploadId = startReply["uploadId"].string
            guard !uploadId.isEmpty else {
                try? handle.close()
                completion(nil, "Upload failed to start.")
                return
            }

            var sentBytes: UInt64 = 0

            func finishUpload() {
                try? handle.close()
                self.request(["t": "uploadFinish", "uploadId": CBOR(uploadId)]) { finishReply in
                    if finishReply == .null {
                        completion(nil, "Lost the connection while finishing upload.")
                        return
                    }
                    let err = finishReply["error"].string
                    if !err.isEmpty {
                        completion(nil, err)
                        return
                    }
                    let path = finishReply["path"].string
                    if path.isEmpty {
                        completion(nil, "Upload failed.")
                    } else {
                        progress?(1.0)
                        completion(path, nil)
                    }
                }
            }

            func failUpload(_ message: String, sendCancel: Bool) {
                try? handle.close()
                if sendCancel && self.state == .connected {
                    self.send(["t": "uploadCancel", "uploadId": CBOR(uploadId)])
                }
                completion(nil, message)
            }

            func pumpNextChunk() {
                let chunk = handle.readData(ofLength: effectiveChunk)
                guard !chunk.isEmpty else {
                    finishUpload()
                    return
                }
                self.request([
                    "t": "uploadChunk",
                    "uploadId": CBOR(uploadId),
                    "data": .bytes(Array(chunk)),
                ]) { chunkReply in
                    if chunkReply == .null {
                        failUpload("Lost the connection while uploading.", sendCancel: false)
                        return
                    }
                    let err = chunkReply["error"].string
                    if !err.isEmpty {
                        failUpload(err, sendCancel: false)
                        return
                    }
                    sentBytes += UInt64(chunk.count)
                    progress?(min(0.99, Double(sentBytes) / Double(totalSize)))
                    pumpNextChunk()
                }
            }

            pumpNextChunk()
        }
    }

    /// Streams an in-memory image or video payload to the remote host in chunks.
    public func uploadMedia(
        data: Data,
        ext: String,
        pasteToAgent agentID: String? = nil,
        chunkSize: Int = 512 * 1024,
        progress: ((Double) -> Void)? = nil,
        completion: @escaping (String?, String?) -> Void
    ) {
        let maxBytes = 256 * 1024 * 1024
        guard !data.isEmpty else {
            completion(nil, "The selected media is empty.")
            return
        }
        guard data.count <= maxBytes else {
            completion(nil, "Media exceeds the 256 MB upload limit.")
            return
        }
        let effectiveChunk = max(16 * 1024, min(chunkSize, 4 * 1024 * 1024))
        var startMsg: [String: CBOR] = ["t": "uploadStart", "ext": CBOR(ext)]
        if let agentID, !agentID.isEmpty {
            startMsg["id"] = CBOR(agentID)
        }
        request(.map(startMsg)) { [weak self] startReply in
            guard let self else {
                completion(nil, "Lost the connection while starting upload.")
                return
            }
            if startReply == .null {
                completion(nil, "Lost the connection while starting upload.")
                return
            }
            let startErr = startReply["error"].string
            if !startErr.isEmpty {
                completion(nil, startErr)
                return
            }
            let uploadId = startReply["uploadId"].string
            guard !uploadId.isEmpty else {
                completion(nil, "Upload failed to start.")
                return
            }

            var offset = data.startIndex
            let total = data.count

            func finishUpload() {
                self.request(["t": "uploadFinish", "uploadId": CBOR(uploadId)]) { finishReply in
                    if finishReply == .null {
                        completion(nil, "Lost the connection while finishing upload.")
                        return
                    }
                    let err = finishReply["error"].string
                    if !err.isEmpty {
                        completion(nil, err)
                        return
                    }
                    let path = finishReply["path"].string
                    if path.isEmpty {
                        completion(nil, "Upload failed.")
                    } else {
                        progress?(1.0)
                        completion(path, nil)
                    }
                }
            }

            func pumpNextChunk() {
                if offset >= data.endIndex {
                    finishUpload()
                    return
                }
                let end = min(data.index(offset, offsetBy: effectiveChunk), data.endIndex)
                let slice = data[offset..<end]
                offset = end
                self.request([
                    "t": "uploadChunk",
                    "uploadId": CBOR(uploadId),
                    "data": .bytes(Array(slice)),
                ]) { chunkReply in
                    if chunkReply == .null {
                        completion(nil, "Lost the connection while uploading.")
                        return
                    }
                    let err = chunkReply["error"].string
                    if !err.isEmpty {
                        completion(nil, err)
                        return
                    }
                    let sent = data.distance(from: data.startIndex, to: offset)
                    progress?(min(0.99, Double(sent) / Double(total)))
                    pumpNextChunk()
                }
            }

            pumpNextChunk()
        }
    }

    /// A message, the way a person types one: the text, then Enter.
    public func say(_ id: String, _ text: String) {
        if !text.isEmpty { paste(id, text) }
        key(id, .enter)
    }

    public func raw(_ id: String, _ bytes: [UInt8]) { input(id, "raw", .bytes(bytes)) }
}
