import CrewKit
import CrewSSH
import Foundation
import Observation
import UIKit

/// Local record of an outgoing message (text and/or images) sent from this
/// iPhone to an agent session so it appears immediately in Chat with live
/// delivery status (waiting for connection, queued while busy, sending,
/// delivered, or failed with retry) and stays bound to its transcript turn.
struct SentAgentMessage: Identifiable, Equatable {
    let id: UUID
    let sentAt: Date
    let text: String
    let rawText: String
    var pendingImages: [PendingImageAttachment]
    var thumbnails: [UIImage]
    var videoFlags: [Bool]
    var localVideoURLs: [URL?]
    var imageFileNames: [String]
    var remotePaths: [String]
    var status: OutgoingMessageStatus
    var forceImmediate: Bool
    var baselineUserItemIDs: Set<String>
    var matchedTurnID: String?

    var isUploading: Bool { status.isSending }

    static func == (lhs: SentAgentMessage, rhs: SentAgentMessage) -> Bool {
        lhs.id == rhs.id &&
        lhs.remotePaths == rhs.remotePaths &&
        lhs.status == rhs.status &&
        lhs.forceImmediate == rhs.forceImmediate &&
        lhs.matchedTurnID == rhs.matchedTurnID
    }
}

/// One computer's crewd, for SwiftUI: a CrewKit Connection over ssh, with
/// what views read copied into observable properties.
@MainActor
@Observable
final class HostModel {
    private(set) var computer: Computer
    private(set) var state: Connection.State = .disconnected
    private(set) var agents: [Agent] = []
    private(set) var recent: [String] = []
    private(set) var messages: [JSON] = []
    private(set) var supervisorState: String = ""
    private(set) var supervisorError: String = ""
    /// Live normalized transcripts, by agent id.
    private(set) var transcripts: [String: TranscriptState] = [:]
    /// Optimistic, queued, and turn-matched outgoing messages sent from this phone, by agent id.
    private(set) var outgoingMessages: [String: [SentAgentMessage]] = [:]
    /// True once this connection has received a live `sessions` frame since its latest connect.
    private(set) var hasReceivedSessionsSinceConnect = false
    /// Cached remote home directory so `~` paths render identically before connect finishes.
    private(set) var cachedHome: String = ""
    /// Live crewd auto-install progress text, when installing on this computer.
    private(set) var installProgress: String?
    private(set) var installError: String?
    /// What was typed in each agent's message box and not sent yet.
    var drafts: [String: String] = [:]

    @ObservationIgnored let connection: Connection
    @ObservationIgnored private let phoneKey: PhoneKey
    @ObservationIgnored private let hostKeyPin: HostKeyPin
    @ObservationIgnored private var installWhenMissing = false
    @ObservationIgnored private var activeInstaller: SSHCrewdInstaller?
    /// The terminal on screen, told straight away when its screen changes,
    /// without going through SwiftUI.
    @ObservationIgnored private var screenWatchers: [String: () -> Void] = [:]
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var wantConnected = false

    /// Called with the host key the computer presented the first time.
    @ObservationIgnored var onHostKey: ((String) -> Void)?
    /// The state or the agents changed.
    @ObservationIgnored var onChange: (() -> Void)?
    /// Pending agent-to-agent messages changed.
    @ObservationIgnored var onMessages: (() -> Void)?
    /// An agent's rendered terminal screen changed (qualified id: "computer/agent").
    @ObservationIgnored var onScreenChange: ((String) -> Void)?
    /// Handles a relayed `crewd --config` request from an agent on this computer.
    @ObservationIgnored var onConfigRequest: ((JSON) -> JSON)?
    /// Handles a relayed `crewd --agents` fleet snapshot request from an agent on this computer.
    @ObservationIgnored var onFleetRequest: (() -> JSON)?
    /// Called when crewd toggles fleet event streaming on or off.
    @ObservationIgnored var onFleetWatch: ((Bool) -> Void)?
    /// Handles a relayed `crewd --send` request from an agent on this computer.
    @ObservationIgnored var onAgentSendRequest: ((JSON, @escaping (JSON) -> Void) -> Void)?
    /// Handles a relayed fleet action request (`fleet_action_req`).
    @ObservationIgnored var onFleetActionRequest: ((JSON, @escaping (JSON) -> Void) -> Void)?
    /// The Supervisor's stream, from this computer's crewd.
    @ObservationIgnored var onStream: (([JSON], Bool, [String]) -> Void)?
    /// A push notification broadcast by this computer's crewd.
    @ObservationIgnored var onNotification: ((CrewNotification) -> Void)?
    /// Terminals a view has attached, and ones the voice supervisor is
    /// reading: each is detached only when neither wants it.
    @ObservationIgnored private var viewAttached: Set<String> = []
    @ObservationIgnored private var voiceReading: [String: Int] = [:]
    @ObservationIgnored private var activeDeliveries: Set<String> = []
    @ObservationIgnored private var awaitingTurnStart: [String: Date] = [:]
    @ObservationIgnored private var turnStartTimers: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastSavedSessionCache: CachedHostSessions?

    init(computer: Computer, key: PhoneKey) {
        self.computer = computer
        self.phoneKey = key
        // The pin is checked on NIO's threads; what it learns comes back
        // here, on the main queue.
        let learned = Relay()
        let pin = HostKeyPin(computer.hostKey) { hostKey in
            DispatchQueue.main.async { learned.handler?(hostKey) }
        }
        self.hostKeyPin = pin
        connection = Connection(queue: .main) {
            if let endpoint = computer.endpoint {
                return SSHTransport(endpoint: endpoint, key: key.privateKey, checkHostKey: pin.check)
            }
            return Unreachable(reason: "\(computer.address) isn't an address: use user@host or user@host:port.")
        }
        learned.handler = { [weak self] hostKey in
            MainActor.assumeIsolated { self?.onHostKey?(hostKey) }
        }
        // The connection calls back on the main queue.
        connection.onChange = { [weak self] in
            MainActor.assumeIsolated { self?.changed() }
        }
        connection.onMessages = { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.messages = self.connection.messages
                self.onMessages?()
            }
        }
        connection.onSupervisorStatus = { [weak self] status in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.supervisorState = status["state"].string ?? ""
                self.supervisorError = status["error"].string ?? ""
            }
        }
        connection.onScreen = { [weak self] id in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.screenWatchers[id]?()
                self.onScreenChange?("\(self.computer.id)/\(id)")
            }
        }
        connection.onTranscript = { [weak self] id in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let state = self.connection.transcripts[id] {
                    self.transcripts[id] = state
                    self.reconcileOutgoingMessages(for: id)
                }
            }
        }
        connection.onConfigRequest = { [weak self] req in
            MainActor.assumeIsolated {
                self?.onConfigRequest?(req) ?? ["ok": false, "error": "config isn't available"]
            }
        }
        connection.onFleetRequest = { [weak self] in
            MainActor.assumeIsolated {
                self?.onFleetRequest?() ?? ["scope": "fleet", "agents": []]
            }
        }
        connection.onFleetWatch = { [weak self] active in
            MainActor.assumeIsolated {
                self?.onFleetWatch?(active)
            }
        }
        connection.onAgentSendRequest = { [weak self] req, reply in
            MainActor.assumeIsolated {
                if let handler = self?.onAgentSendRequest {
                    handler(req, reply)
                } else {
                    reply(["ok": false, "error": "Messaging isn't available."])
                }
            }
        }
        connection.onFleetActionRequest = { [weak self] req, reply in
            MainActor.assumeIsolated {
                if let handler = self?.onFleetActionRequest {
                    handler(req, reply)
                } else {
                    reply(["ok": false, "error": "Fleet actions aren't available."])
                }
            }
        }
        connection.onStream = { [weak self] entries, reset, seen in
            MainActor.assumeIsolated {
                self?.onStream?(entries, reset, seen)
            }
        }
        connection.onNotification = { [weak self] notification in
            MainActor.assumeIsolated {
                self?.onNotification?(notification)
            }
        }
        loadCachedSessions()
        loadPersistedOutbox()
    }

    var name: String { computer.name }

    /// True once connected AND live session state has arrived on this connection.
    var isLive: Bool { state == .connected && hasReceivedSessionsSinceConnect }

    /// True while connecting or awaiting the initial `sessions` frame right after `welcome`.
    var isConnectingInPlace: Bool {
        state == .connecting || (state == .connected && !hasReceivedSessionsSinceConnect)
    }

    func agent(_ id: String) -> Agent? { agents.first { $0.id == id } }

    func screen(_ id: String) -> Screen? { connection.screens[id] }

    func transcript(_ id: String) -> TranscriptState { transcripts[id] ?? TranscriptState() }

    var supportsTranscript: Bool { connection.welcome?.supportsTranscript == true }

    /// Calls `watcher` whenever agent `id`'s screen changes; nil stops.
    func watchScreen(_ id: String, _ watcher: (() -> Void)?) { screenWatchers[id] = watcher }

    func displayPath(_ path: String) -> String {
        if let home = connection.welcome?.home, !home.isEmpty {
            return connection.displayPath(path)
        }
        return CachedHostSessions(home: cachedHome).displayPath(path)
    }

    // MARK: Connecting

    var isInstalling: Bool { installProgress != nil }

    var canInstallCrewd: Bool {
        guard !isInstalling, computer.endpoint != nil, Self.crewdBundleData() != nil else { return false }
        switch state {
        case .incompatible:
            return true
        case .failed(let reason):
            return crewdIsMissing(reason ?? "")
        default:
            return false
        }
    }

    var isIncompatibleCrewd: Bool {
        if case .incompatible = state { return true }
        return false
    }

    func setInstallWhenMissing(_ value: Bool) {
        installWhenMissing = value
    }

    func connect() {
        guard !isInstalling else { return }
        wantConnected = true
        installError = nil
        retry?.cancel()
        hasReceivedSessionsSinceConnect = false
        connection.connect()
    }

    /// Tears down a potentially half-open socket and starts a fresh SSH connection immediately.
    func forceReconnect() {
        guard !isInstalling else { return }
        wantConnected = true
        failures = 0
        installError = nil
        retry?.cancel()
        hasReceivedSessionsSinceConnect = false
        connection.disconnect()
        connection.connect()
    }

    /// Called when iOS reports the network path became available or changed
    /// interfaces (e.g. Wi-Fi <-> Cellular): cancels backoff and probes stale links.
    func handleNetworkAvailable() {
        guard wantConnected, !isInstalling else { return }
        switch state {
        case .failed where !isLasting, .disconnected:
            failures = 0
            retry?.cancel()
            hasReceivedSessionsSinceConnect = false
            connection.connect()
        case .connected:
            let stale = connection.lastActivityAt.map { Date().timeIntervalSince($0) > 5.0 } ?? true
            guard stale else {
                drainAllQueues()
                return
            }
            Task { @MainActor [weak self] in
                guard let self, self.state == .connected else { return }
                let alive = await self.probeConnection(agentID: self.agents.first?.id, timeoutSeconds: 4.0)
                if !alive && self.state == .connected {
                    self.forceReconnect()
                } else {
                    self.drainAllQueues()
                }
            }
        default:
            break
        }
    }

    func disconnect() {
        wantConnected = false
        retry?.cancel()
        activeInstaller?.cancel()
        activeInstaller = nil
        installProgress = nil
        hasReceivedSessionsSinceConnect = false
        connection.disconnect()
    }

    /// Uploads the bundled `crewd-bundle.tar.gz` over ssh and runs `crewd/install.sh`,
    /// then automatically reconnects on success.
    func installCrewd(replace: Bool? = nil) {
        guard !isInstalling, let endpoint = computer.endpoint else { return }
        guard let bundle = Self.crewdBundleData() else {
            installError = SSHCrewdInstaller.InstallError.missingBundle.localizedDescription
            onChange?()
            return
        }
        let shouldReplace = replace ?? isIncompatibleCrewd
        retry?.cancel()
        wantConnected = true
        installWhenMissing = false
        installError = nil
        installProgress = "Sending crewd to \(name)…"
        onChange?()

        let installer = SSHCrewdInstaller()
        activeInstaller = installer
        let hostName = name
        installer.install(
            endpoint: endpoint,
            key: phoneKey.privateKey,
            bundle: bundle,
            replace: shouldReplace,
            checkHostKey: hostKeyPin.check,
            onProgress: { [weak self] step in
                DispatchQueue.main.async {
                    guard let self, self.activeInstaller === installer else { return }
                    switch step {
                    case .sending:
                        self.installProgress = "Sending crewd to \(hostName)…"
                    case .building:
                        self.installProgress = "Building crewd on \(hostName)…"
                    case .installing:
                        self.installProgress = "Installing crewd on \(hostName)…"
                    }
                }
            },
            completion: { [weak self] result in
                DispatchQueue.main.async {
                    guard let self, self.activeInstaller === installer else { return }
                    self.activeInstaller = nil
                    self.installProgress = nil
                    switch result {
                    case .success:
                        self.installError = nil
                        self.failures = 0
                        self.connection.connect()
                    case .failure(let error):
                        self.installError = error.localizedDescription
                    }
                    self.onChange?()
                }
            }
        )
    }

    private static func crewdBundleData() -> Data? {
        guard let url = Bundle.main.url(forResource: "crewd-bundle", withExtension: "tar.gz") else { return nil }
        return try? Data(contentsOf: url)
    }

    /// Why it isn't connected, in words; nil when it is, is connecting, or is installing.
    var problem: String? {
        if isInstalling { return nil }
        if let installError { return installError }
        switch state {
        case .connected, .connecting, .disconnected:
            return nil
        case .incompatible:
            return "crewd on \(name) is a different version from this app's."
        case .failed(let reason):
            guard let reason else { return "\(name) closed the connection." }
            if crewdIsMissing(reason) {
                return "crewd isn't installed on \(name)."
            }
            return reason
        }
    }

    /// Problems trying again won't fix.
    private var isLasting: Bool {
        switch state {
        case .incompatible: return true
        case .failed(let reason):
            let reason = reason ?? ""
            return crewdIsMissing(reason) || reason.contains("host key") || reason.contains("didn't accept")
        default: return false
        }
    }

    private func changed() {
        state = connection.state
        if case .connected = state {
            if connection.hasReceivedSessions {
                hasReceivedSessionsSinceConnect = true
                agents = connection.agents
                recent = connection.recent
                if let home = connection.welcome?.home, !home.isEmpty {
                    cachedHome = home
                }
                saveCachedSessions()
            }
            failures = 0
            installError = nil
            installWhenMissing = false
            for agent in agents {
                if OutgoingMessagePolicy.isAgentBusy(agent) {
                    clearAwaitingTurnStart(for: agent.id)
                }
            }
            syncWaitingStatusesOnConnect()
            drainAllQueues()
        } else {
            hasReceivedSessionsSinceConnect = false
            markQueuedAsWaitingForConnection()
        }
        if case .failed(let reason) = state, wantConnected,
           crewdIsMissing(reason ?? ""), installWhenMissing, !isInstalling,
           Self.crewdBundleData() != nil {
            installCrewd(replace: false)
            return
        }
        if case .failed = state, wantConnected, !isLasting {
            // Try again, waiting longer each time, up to half a minute.
            failures += 1
            let delay = min(30.0, pow(2.0, Double(min(failures, 5))))
            retry?.cancel()
            retry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self, self.wantConnected else { return }
                self.connection.connect()
            }
        }
        onChange?()
    }

    // MARK: Agents and terminals

    func attach(_ id: String, rows: Int, columns: Int) {
        viewAttached.insert(id)
        connection.attach(id, rows: rows, columns: columns)
    }

    func detach(_ id: String) {
        viewAttached.remove(id)
        if voiceReading[id] == nil { connection.detach(id) }
    }

    func watchTranscript(_ id: String, limit: Int = 250) {
        connection.watchTranscript(id, limit: limit)
    }

    func unwatchTranscript(_ id: String) {
        connection.unwatchTranscript(id)
        transcripts[id] = nil
    }

    /// Starts an unstarted agent at a desktop-friendly size without stealing
    /// resize from an already-running session.
    func startIfNeeded(_ id: String) {
        guard let found = agent(id), !found.started else { return }
        connection.attach(id, rows: Self.readingSize.rows, columns: Self.readingSize.columns)
        connection.detach(id)
    }

    /// The size the voice supervisor reads a terminal at when nothing here
    /// shows it. (Attaching sets the terminal's size; crewd has no way to
    /// look without.)
    static let readingSize = (rows: 50, columns: 100)

    /// The visible screen, one string per row, for the voice supervisor.
    /// A terminal nothing here watches is attached for the moment it takes.
    func readScreen(_ id: String) async -> [String]? {
        guard state == .connected, let found = agent(id) else { return nil }
        if let screen = connection.screens[id], screen.hasContent {
            return Self.extractLines(from: screen, limit: 200)
        }
        guard found.started else { return [] }
        // Prefer crewd's `peek` RPC: includes scrollback, no resize, no redraw wait.
        if connection.welcome?.supportsPeek == true {
            return await withCheckedContinuation { continuation in
                connection.peek(id, lines: 120) { continuation.resume(returning: $0) }
            }
        }
        voiceReading[id, default: 0] += 1
        defer {
            voiceReading[id, default: 1] -= 1
            if voiceReading[id] == 0 {
                voiceReading[id] = nil
                if !viewAttached.contains(id) { connection.detach(id) }
            }
        }
        if !viewAttached.contains(id) && voiceReading[id] == 1 {
            connection.attach(id, rows: Self.readingSize.rows, columns: Self.readingSize.columns)
        }
        // The snapshot, then a brief moment for the agent to redraw at this size.
        for _ in 0..<15 {
            if connection.screens[id]?.hasContent == true { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard let screen = connection.screens[id], screen.hasContent else { return nil }
        try? await Task.sleep(for: .milliseconds(150))
        return connection.screens[id].map { Self.extractLines(from: $0, limit: 200) }
    }

    private static func extractLines(from screen: Screen, limit: Int) -> [String] {
        var collected: [String] = []
        let allRows = screen.scrollback + screen.screen
        for row in allRows.reversed() {
            var line = Rows.text(row)
            while let last = line.last, last.isWhitespace { line.removeLast() }
            if !line.trimmingCharacters(in: .whitespaces).isEmpty {
                collected.append(line)
                if collected.count >= limit { break }
            }
        }
        return collected.reversed()
    }
    func view(_ id: String) { connection.view(id) }
    func unview(_ id: String) { connection.unview(id) }

    var supportsPasteImage: Bool { connection.welcome?.supportsPasteImage == true }
    var supportsUploadImage: Bool { connection.welcome?.supportsUploadImage == true }
    var supportsUploadMedia: Bool { connection.welcome?.supportsUploadMedia == true }

    struct ImageUploadError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Uploads an image or video attachment to this computer. Videos always use
    /// chunked `uploadMedia` streaming; images use chunked streaming when
    /// supported and large, or `pasteImage`/`uploadImage` for backwards compatibility.
    func uploadMedia(
        _ item: PendingImageAttachment,
        pasteToAgent agentID: String? = nil,
        onProgress: (@MainActor (Double) -> Void)? = nil
    ) async throws -> String {
        guard state == .connected else {
            throw ImageUploadError(message: "\(name) isn't connected.")
        }
        let progressBridge: ((Double) -> Void)? = onProgress.map { callback in
            { frac in
                Task { @MainActor in
                    callback(frac)
                }
            }
        }
        if item.isVideo {
            guard supportsUploadMedia else {
                throw ImageUploadError(message: "Update crewd on \(name) to upload videos.")
            }
            if let fileURL = item.fileURL {
                return try await withCheckedThrowingContinuation { continuation in
                    connection.uploadMedia(fileURL: fileURL, ext: item.ext, pasteToAgent: agentID, progress: progressBridge) { path, error in
                        if let path {
                            continuation.resume(returning: path)
                        } else {
                            continuation.resume(throwing: ImageUploadError(message: error ?? "Couldn't upload video."))
                        }
                    }
                }
            }
            return try await withCheckedThrowingContinuation { continuation in
                connection.uploadMedia(data: item.data, ext: item.ext, pasteToAgent: agentID, progress: progressBridge) { path, error in
                    if let path {
                        continuation.resume(returning: path)
                    } else {
                        continuation.resume(throwing: ImageUploadError(message: error ?? "Couldn't upload video."))
                    }
                }
            }
        }

        if supportsUploadMedia && item.data.count > 2 * 1024 * 1024 {
            return try await withCheckedThrowingContinuation { continuation in
                connection.uploadMedia(data: item.data, ext: item.ext, pasteToAgent: agentID, progress: progressBridge) { path, error in
                    if let path {
                        continuation.resume(returning: path)
                    } else {
                        continuation.resume(throwing: ImageUploadError(message: error ?? "Couldn't upload image."))
                    }
                }
            }
        }
        if let agentID {
            let path = try await pasteImage(agentID, data: item.data, ext: item.ext)
            onProgress?(1.0)
            return path
        }
        let path = try await uploadImage(data: item.data, ext: item.ext)
        onProgress?(1.0)
        return path
    }

    /// Uploads an image to this computer and pastes its remote path into a running agent.
    func pasteImage(_ id: String, data: Data, ext: String) async throws -> String {
        guard state == .connected else {
            throw ImageUploadError(message: "\(name) isn't connected.")
        }
        guard supportsPasteImage else {
            throw ImageUploadError(message: "Update crewd on \(name) to upload images.")
        }
        return try await withCheckedThrowingContinuation { continuation in
            connection.pasteImage(id, data: data, ext: ext) { path, error in
                if let path {
                    continuation.resume(returning: path)
                } else {
                    continuation.resume(throwing: ImageUploadError(message: error ?? "Couldn't upload image."))
                }
            }
        }
    }

    /// Uploads an image to this computer without targeting a terminal (for the headless Supervisor).
    func uploadImage(data: Data, ext: String) async throws -> String {
        guard state == .connected else {
            throw ImageUploadError(message: "\(name) isn't connected.")
        }
        guard supportsUploadImage else {
            throw ImageUploadError(message: "Update crewd on \(name) to upload images to the Supervisor.")
        }
        return try await withCheckedThrowingContinuation { continuation in
            connection.uploadImage(data: data, ext: ext) { path, error in
                if let path {
                    continuation.resume(returning: path)
                } else {
                    continuation.resume(throwing: ImageUploadError(message: error ?? "Couldn't upload image."))
                }
            }
        }
    }

    // MARK: Reliable Outgoing Message Queue

    /// Enqueues a text and/or image message for an agent in Chat mode.
    /// - Immediately shows an optimistic bubble in Chat so nothing disappears.
    /// - Queues safely while offline or while the agent is working/blocked.
    /// - Verifies link liveness before pasting and awaits a FIFO server ACK.
    func enqueueMessage(_ id: String, text: String, images: [PendingImageAttachment] = []) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !images.isEmpty else { return }

        let baselineIDs = Set(transcript(id).items.filter { $0.kind == .user }.map(\.id))
        let recordID = UUID()
        let imageFiles = persistPendingImages(images, messageID: recordID)

        let existing = outgoingMessages[id] ?? []
        let hasBlockingEarlier = existing.contains {
            $0.matchedTurnID == nil && ($0.status.isWaitingToSend || $0.status.isSending)
        }
        let initial = OutgoingMessagePolicy.initialStatus(
            connected: state == .connected,
            agent: agent(id),
            hasBlockingEarlierMessage: hasBlockingEarlier,
            awaitingTurnStart: awaitingTurnStart[id] != nil
        )
        // Store initial state as queued/waiting; `drainQueue` immediately flips
        // eligible messages into `.sending` so delivery runs through one path.
        let storedInitial: OutgoingMessageStatus = (initial == .waitingForConnection) ? .waitingForConnection : .queuedWhileBusy

        let record = SentAgentMessage(
            id: recordID,
            sentAt: Date(),
            text: trimmed,
            rawText: text,
            pendingImages: images,
            thumbnails: images.map(\.thumbnail),
            videoFlags: images.map(\.isVideo),
            localVideoURLs: images.map(\.fileURL),
            imageFileNames: imageFiles,
            remotePaths: [],
            status: storedInitial,
            forceImmediate: false,
            baselineUserItemIDs: baselineIDs,
            matchedTurnID: nil
        )
        outgoingMessages[id, default: []].append(record)
        savePersistedOutbox()

        if state != .connected && state != .connecting {
            connect()
        }
        drainQueue(for: id)
    }

    /// Forces a queued message to send immediately even while the agent is busy
    /// (for mid-turn steering). Still checks connection liveness and awaits ACK.
    func sendQueuedNow(_ messageID: UUID, forAgent id: String) {
        updateOutgoingRecord(id: messageID, forAgent: id) { record in
            record.forceImmediate = true
            if record.status.isActionableFailure {
                record.status = state == .connected ? .queuedWhileBusy : .waitingForConnection
            }
        }
        savePersistedOutbox()
        if state != .connected && state != .connecting {
            connect()
        }
        drainQueue(for: id)
    }

    /// Retries a failed or unconfirmed outgoing message.
    func retryOutgoingMessage(_ messageID: UUID, forAgent id: String) {
        updateOutgoingRecord(id: messageID, forAgent: id) { record in
            record.status = state == .connected ? .queuedWhileBusy : .waitingForConnection
        }
        savePersistedOutbox()
        if state != .connected && state != .connecting {
            connect()
        }
        drainQueue(for: id)
    }

    /// Cancels a queued, offline, or failed message and optionally restores its
    /// text to the composer draft if the draft box is empty.
    func cancelOutgoingMessage(_ messageID: UUID, forAgent id: String, restoreDraft: Bool = true) {
        guard var list = outgoingMessages[id],
              let idx = list.firstIndex(where: { $0.id == messageID }),
              !list[idx].status.isSending else { return }
        let removed = list.remove(at: idx)
        outgoingMessages[id] = list
        deletePersistedImages(removed.imageFileNames)
        if restoreDraft,
           !removed.text.isEmpty,
           (drafts[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            drafts[id] = removed.rawText
        }
        savePersistedOutbox()
        drainQueue(for: id)
    }

    /// Sends text and/or images immediately from Terminal's `MessageSheet`,
    /// throwing on error while keeping thumbnails bound for Chat mode.
    func sendWithImages(_ id: String, text: String, images: [PendingImageAttachment]) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !images.isEmpty else { return }
        if images.isEmpty {
            startIfNeeded(id)
            say(id, text)
            return
        }
        guard state == .connected else {
            throw ImageUploadError(message: "\(name) isn't connected.")
        }
        if agent(id)?.running != true {
            startIfNeeded(id)
            for _ in 0..<40 {
                if agent(id)?.running == true { break }
                try? await Task.sleep(for: .milliseconds(75))
            }
        }
        guard agent(id)?.running == true else {
            throw ImageUploadError(message: "The agent isn't running yet. Try again in a moment.")
        }

        let baselineIDs = Set(transcript(id).items.filter { $0.kind == .user }.map(\.id))
        let recordID = UUID()
        let firstNoun = images.first?.isVideo == true ? "video" : "image"
        let record = SentAgentMessage(
            id: recordID,
            sentAt: Date(),
            text: trimmed,
            rawText: text,
            pendingImages: images,
            thumbnails: images.map(\.thumbnail),
            videoFlags: images.map(\.isVideo),
            localVideoURLs: images.map(\.fileURL),
            imageFileNames: [],
            remotePaths: [],
            status: .sending(detail: "Uploading \(firstNoun)…"),
            forceImmediate: true,
            baselineUserItemIDs: baselineIDs,
            matchedTurnID: nil
        )
        outgoingMessages[id, default: []].append(record)

        var uploadedPaths: [String] = []
        do {
            for (index, img) in images.enumerated() {
                if index > 0 {
                    connection.paste(id, " ")
                    try? await Task.sleep(for: .milliseconds(40))
                }
                let path = try await uploadMedia(img, pasteToAgent: id)
                UploadedImageCache.shared.store(img.thumbnail, forRemotePath: path)
                if img.isVideo, let localURL = img.fileURL {
                    UploadedImageCache.shared.storeVideo(from: localURL, forRemotePath: path)
                }
                uploadedPaths.append(path)
                updateOutgoingRecord(id: recordID, forAgent: id) { $0.remotePaths = uploadedPaths }
                try? await Task.sleep(for: .milliseconds(90))
            }
            if !trimmed.isEmpty {
                connection.paste(id, " " + text)
                try? await Task.sleep(for: .milliseconds(60))
            }
            connection.key(id, .enter)
            updateOutgoingRecord(id: recordID, forAgent: id) {
                $0.pendingImages = []
                $0.status = .delivered
            }
            reconcileOutgoingMessages(for: id)
        } catch {
            if var list = outgoingMessages[id] {
                list.removeAll { $0.id == recordID }
                outgoingMessages[id] = list
            }
            throw error
        }
    }

    func turnImageCacheKey(agentID: String, turnID: String) -> String {
        "\(computer.id):\(agentID):\(turnID)"
    }

    /// Pending, queued, failed, or recently delivered outgoing messages that
    /// haven't yet appeared as a user turn in the agent's transcript stream.
    func pendingOutgoingMessages(for agentID: String) -> [SentAgentMessage] {
        (outgoingMessages[agentID] ?? []).filter { $0.matchedTurnID == nil }
    }

    /// Resolves media paths and/or in-memory thumbnails to display alongside a
    /// transcript turn's user prompt.
    func resolvedTurnImages(for agentID: String, turn: TranscriptTurn) -> (paths: [String], directImages: [UIImage], videoFlags: [Bool], videoURLs: [URL?]) {
        if let matched = (outgoingMessages[agentID] ?? []).first(where: { $0.matchedTurnID == turn.id }) {
            return (matched.remotePaths, matched.thumbnails, matched.videoFlags, matched.localVideoURLs)
        }
        let persisted = UploadedImageCache.shared.paths(forTurnKey: turnImageCacheKey(agentID: agentID, turnID: turn.id))
        if !persisted.isEmpty {
            return (persisted, [], [], [])
        }
        return (turn.userImages, [], [], [])
    }

    private func updateOutgoingRecord(id recordID: UUID, forAgent agentID: String, mutate: (inout SentAgentMessage) -> Void) {
        guard var list = outgoingMessages[agentID],
              let idx = list.firstIndex(where: { $0.id == recordID }) else { return }
        mutate(&list[idx])
        outgoingMessages[agentID] = list
    }

    private func markQueuedAsWaitingForConnection() {
        var changed = false
        for agentID in outgoingMessages.keys {
            guard var list = outgoingMessages[agentID] else { continue }
            for idx in list.indices where list[idx].matchedTurnID == nil && list[idx].status == .queuedWhileBusy {
                list[idx].status = .waitingForConnection
                changed = true
            }
            outgoingMessages[agentID] = list
        }
        if changed { savePersistedOutbox() }
    }

    private func syncWaitingStatusesOnConnect() {
        var changed = false
        for agentID in outgoingMessages.keys {
            guard var list = outgoingMessages[agentID] else { continue }
            let busy = OutgoingMessagePolicy.isAgentBusy(agent(agentID)) || awaitingTurnStart[agentID] != nil
            for idx in list.indices where list[idx].matchedTurnID == nil && list[idx].status == .waitingForConnection {
                if busy && !list[idx].forceImmediate {
                    list[idx].status = .queuedWhileBusy
                    changed = true
                }
            }
            outgoingMessages[agentID] = list
        }
        if changed { savePersistedOutbox() }
    }

    private func clearAwaitingTurnStart(for agentID: String) {
        awaitingTurnStart.removeValue(forKey: agentID)
        turnStartTimers.removeValue(forKey: agentID)?.cancel()
    }

    private func markAwaitingTurnStart(for agentID: String) {
        awaitingTurnStart[agentID] = Date()
        turnStartTimers[agentID]?.cancel()
        turnStartTimers[agentID] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4.0))
            guard !Task.isCancelled, let self else { return }
            self.awaitingTurnStart.removeValue(forKey: agentID)
            self.turnStartTimers.removeValue(forKey: agentID)
            self.drainQueue(for: agentID)
        }
    }

    private func drainAllQueues() {
        for agentID in Array(outgoingMessages.keys) {
            drainQueue(for: agentID)
        }
    }

    private func drainQueue(for agentID: String) {
        guard state == .connected, !activeDeliveries.contains(agentID) else { return }
        guard let list = outgoingMessages[agentID] else { return }

        // Wait briefly for the initial `sessions` frame after reconnect so we
        // know whether the agent is currently busy before sending.
        if !hasReceivedSessionsSinceConnect && agents.isEmpty {
            return
        }

        let liveAgent = agent(agentID)
        let isAnotherSending = list.contains { $0.matchedTurnID == nil && $0.status.isSending }
        let awaitingTurn = awaitingTurnStart[agentID] != nil

        // Prefer a user-forced "Send now" item if any; otherwise preserve strict FIFO order.
        let candidate: SentAgentMessage?
        if let forced = list.first(where: {
            $0.matchedTurnID == nil && $0.forceImmediate && $0.status.isWaitingToSend
        }) {
            candidate = forced
        } else if let firstWaiting = list.first(where: {
            $0.matchedTurnID == nil && $0.status.isWaitingToSend
        }), OutgoingMessagePolicy.canStartDelivery(
            status: firstWaiting.status,
            forceImmediate: firstWaiting.forceImmediate,
            connected: true,
            agent: liveAgent,
            isAnotherMessageSending: isAnotherSending,
            awaitingTurnStart: awaitingTurn
        ) {
            candidate = firstWaiting
        } else {
            candidate = nil
        }

        guard let message = candidate else { return }
        activeDeliveries.insert(agentID)
        Task { @MainActor [weak self] in
            await self?.deliver(messageID: message.id, forAgent: agentID)
        }
    }

    private func deliver(messageID: UUID, forAgent agentID: String) async {
        defer {
            activeDeliveries.remove(agentID)
            drainQueue(for: agentID)
        }

        guard let record = outgoingMessages[agentID]?.first(where: { $0.id == messageID }) else { return }
        guard state == .connected else {
            updateOutgoingRecord(id: messageID, forAgent: agentID) { $0.status = .waitingForConnection }
            savePersistedOutbox()
            return
        }

        // Pre-flight liveness check if the link has been silent for > 3s so a
        // zombie half-open cellular socket is caught BEFORE writing to the PTY.
        let isStale = connection.lastActivityAt.map { Date().timeIntervalSince($0) > 3.0 } ?? true
        if isStale {
            updateOutgoingRecord(id: messageID, forAgent: agentID) { $0.status = .sending(detail: "Checking connection…") }
            let alive = await probeConnection(agentID: agentID, timeoutSeconds: 5.0)
            guard alive, state == .connected else {
                updateOutgoingRecord(id: messageID, forAgent: agentID) { $0.status = .waitingForConnection }
                savePersistedOutbox()
                forceReconnect()
                return
            }
            // Re-check busy state in case agent became busy while probing (unless forced).
            if let fresh = outgoingMessages[agentID]?.first(where: { $0.id == messageID }),
               !fresh.forceImmediate,
               OutgoingMessagePolicy.isAgentBusy(agent(agentID)) {
                updateOutgoingRecord(id: messageID, forAgent: agentID) { $0.status = .queuedWhileBusy }
                savePersistedOutbox()
                return
            }
        }

        // Ensure agent process is running before sending.
        if agent(agentID)?.running != true {
            updateOutgoingRecord(id: messageID, forAgent: agentID) { $0.status = .sending(detail: "Starting session…") }
            startIfNeeded(agentID)
            for _ in 0..<45 {
                if agent(agentID)?.running == true || state != .connected { break }
                try? await Task.sleep(for: .milliseconds(75))
            }
            guard state == .connected else {
                updateOutgoingRecord(id: messageID, forAgent: agentID) { $0.status = .waitingForConnection }
                savePersistedOutbox()
                return
            }
            guard agent(agentID)?.running == true else {
                updateOutgoingRecord(id: messageID, forAgent: agentID) {
                    $0.status = .failed(reason: "The agent isn't running yet.", uncertain: false)
                }
                savePersistedOutbox()
                return
            }
        }

        // Refresh baseline user IDs right before injection so any turns that
        // arrived while queued don't falsely claim this message.
        let freshBaseline = Set(transcript(agentID).items.filter { $0.kind == .user }.map(\.id))
        updateOutgoingRecord(id: messageID, forAgent: agentID) {
            $0.baselineUserItemIDs.formUnion(freshBaseline)
        }

        // Reload pending images from disk if this message survived an app restart.
        var pendingImages = record.pendingImages
        if pendingImages.isEmpty && !record.imageFileNames.isEmpty {
            pendingImages = loadPersistedImages(record.imageFileNames)
        }

        var uploadedPaths = record.remotePaths
        if !pendingImages.isEmpty {
            let hasVideos = pendingImages.contains(where: \.isVideo)
            if hasVideos && !supportsUploadMedia {
                updateOutgoingRecord(id: messageID, forAgent: agentID) {
                    $0.status = .failed(reason: "Update crewd on \(name) to upload videos.", uncertain: false)
                }
                savePersistedOutbox()
                return
            }
            guard supportsPasteImage || supportsUploadMedia else {
                updateOutgoingRecord(id: messageID, forAgent: agentID) {
                    $0.status = .failed(reason: "Update crewd on \(name) to upload media.", uncertain: false)
                }
                savePersistedOutbox()
                return
            }

            for (index, img) in pendingImages.enumerated() {
                let noun = img.isVideo ? "video" : "image"
                let baseLabel = pendingImages.count > 1
                    ? "Uploading \(noun) \(index + 1) of \(pendingImages.count)"
                    : "Uploading \(noun)"
                updateOutgoingRecord(id: messageID, forAgent: agentID) { $0.status = .sending(detail: "\(baseLabel)…") }
                do {
                    if index > 0 {
                        connection.paste(agentID, " ")
                        try? await Task.sleep(for: .milliseconds(40))
                    }
                    let path = try await uploadMedia(img, pasteToAgent: agentID) { [weak self] frac in
                        guard img.isVideo else { return }
                        let pct = Int((frac * 100).rounded())
                        self?.updateOutgoingRecord(id: messageID, forAgent: agentID) {
                            $0.status = .sending(detail: "\(baseLabel)… \(pct)%")
                        }
                    }
                    UploadedImageCache.shared.store(img.thumbnail, forRemotePath: path)
                    if img.isVideo, let localURL = img.fileURL {
                        UploadedImageCache.shared.storeVideo(from: localURL, forRemotePath: path)
                    }
                    uploadedPaths.append(path)
                    updateOutgoingRecord(id: messageID, forAgent: agentID) { $0.remotePaths = uploadedPaths }
                    try? await Task.sleep(for: .milliseconds(90))
                } catch {
                    if state != .connected && index == 0 {
                        updateOutgoingRecord(id: messageID, forAgent: agentID) { $0.status = .waitingForConnection }
                    } else {
                        updateOutgoingRecord(id: messageID, forAgent: agentID) {
                            $0.status = .failed(reason: error.localizedDescription, uncertain: index > 0)
                        }
                    }
                    savePersistedOutbox()
                    return
                }
            }

            updateOutgoingRecord(id: messageID, forAgent: agentID) { $0.status = .sending(detail: "Sending…") }
            if !record.text.isEmpty {
                connection.paste(agentID, " " + record.rawText)
                try? await Task.sleep(for: .milliseconds(60))
            }
            connection.key(agentID, .enter)
        } else {
            updateOutgoingRecord(id: messageID, forAgent: agentID) { $0.status = .sending(detail: "Sending…") }
            connection.say(agentID, record.rawText)
        }

        // Post-send FIFO ACK: confirms crewd processed the preceding input frames
        // on the same ordered SSH stream before marking the message delivered.
        let confirmed = await probeConnection(agentID: agentID, timeoutSeconds: 8.0)
        if confirmed {
            let filesToDelete = outgoingMessages[agentID]?.first(where: { $0.id == messageID })?.imageFileNames ?? []
            deletePersistedImages(filesToDelete)
            updateOutgoingRecord(id: messageID, forAgent: agentID) {
                $0.pendingImages = []
                $0.imageFileNames = []
                $0.status = .delivered
            }
            markAwaitingTurnStart(for: agentID)
            savePersistedOutbox()
            reconcileOutgoingMessages(for: agentID)
        } else {
            updateOutgoingRecord(id: messageID, forAgent: agentID) {
                $0.status = .failed(reason: "Connection dropped before delivery could be confirmed.", uncertain: true)
            }
            savePersistedOutbox()
            if state == .connected {
                forceReconnect()
            }
        }
    }

    /// Lightweight FIFO RPC round-trip to verify the SSH connection to crewd is
    /// alive and has processed all preceding frames on this stream.
    private func probeConnection(agentID: String?, timeoutSeconds: Double) async -> Bool {
        guard state == .connected else { return false }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            var finished = false
            let complete: @MainActor (Bool) -> Void = { ok in
                guard !finished else { return }
                finished = true
                continuation.resume(returning: ok)
            }
            if let agentID, connection.welcome?.supportsPeek == true {
                connection.peek(agentID, lines: 1) { lines in
                    MainActor.assumeIsolated {
                        complete(lines != nil)
                    }
                }
            } else {
                connection.complete("") { [weak self] _ in
                    MainActor.assumeIsolated {
                        complete(self?.state == .connected)
                    }
                }
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                complete(false)
            }
        }
    }

    private func reconcileOutgoingMessages(for agentID: String) {
        guard var list = outgoingMessages[agentID], !list.isEmpty else { return }
        let items = transcripts[agentID]?.items ?? []
        let turns = TranscriptTurn.group(items: items, agentIsWorking: false)
        var claimed = Set(list.compactMap(\.matchedTurnID))
        var changed = false

        for idx in list.indices where list[idx].matchedTurnID == nil {
            // Only delivered or uncertain-failed messages could have landed in the transcript.
            let status = list[idx].status
            let canMatch: Bool
            switch status {
            case .delivered:
                canMatch = true
            case .failed(_, let uncertain):
                canMatch = uncertain
            default:
                canMatch = false
            }
            guard canMatch else { continue }

            let record = list[idx]
            if let turn = OutgoingMessagePolicy.matchTurn(
                text: record.text,
                remotePaths: record.remotePaths,
                hasImages: !record.thumbnails.isEmpty || !record.remotePaths.isEmpty,
                baselineUserItemIDs: record.baselineUserItemIDs,
                turns: turns,
                claimedTurnIDs: claimed
            ) {
                list[idx].matchedTurnID = turn.id
                if case .failed = list[idx].status {
                    deletePersistedImages(list[idx].imageFileNames)
                    list[idx].imageFileNames = []
                    list[idx].pendingImages = []
                    list[idx].status = .delivered
                }
                claimed.insert(turn.id)
                changed = true
                if !record.remotePaths.isEmpty {
                    UploadedImageCache.shared.bindPaths(
                        record.remotePaths,
                        toTurnKey: turnImageCacheKey(agentID: agentID, turnID: turn.id)
                    )
                }
                for (i, path) in turn.userImages.enumerated() where i < record.thumbnails.count && path != "image" {
                    UploadedImageCache.shared.store(record.thumbnails[i], forRemotePath: path)
                }
            }
        }

        if changed {
            // Drop matched text-only records to keep memory bounded; keep image
            // records so thumbnails stay instantly bound to their turns.
            list.removeAll { $0.matchedTurnID != nil && $0.thumbnails.isEmpty && $0.remotePaths.isEmpty }
            outgoingMessages[agentID] = list
            savePersistedOutbox()
        }
    }

    // MARK: Session List Cache (Prevents Launch Layout Jumping)

    private var cachedSessionsURL: URL {
        URL.applicationSupportDirectory
            .appending(path: "crew/cached-sessions/\(computer.id).json")
    }

    private func loadCachedSessions() {
        guard let data = try? Data(contentsOf: cachedSessionsURL),
              let cached = try? JSONDecoder().decode(CachedHostSessions.self, from: data) else {
            return
        }
        lastSavedSessionCache = cached
        cachedHome = cached.home
        agents = cached.agents.map { $0.toPlaceholderAgent() }
        recent = cached.recent
    }

    private func saveCachedSessions() {
        let snapshot = CachedHostSessions(home: cachedHome, liveAgents: agents, recent: recent)
        guard snapshot != lastSavedSessionCache else { return }
        lastSavedSessionCache = snapshot
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: cachedSessionsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: cachedSessionsURL, options: [.atomic, .completeFileProtection])
    }

    func clearCachedSessions() {
        lastSavedSessionCache = nil
        try? FileManager.default.removeItem(at: cachedSessionsURL)
    }

    // MARK: Outbox Disk Persistence

    private var outboxURL: URL {
        URL.applicationSupportDirectory
            .appending(path: "crew/agent-outbox/\(computer.id).json")
    }

    private var outboxImagesDir: URL {
        URL.cachesDirectory.appending(path: "crew-outbox-images")
    }

    private func persistPendingImages(_ images: [PendingImageAttachment], messageID: UUID) -> [String] {
        guard !images.isEmpty else { return [] }
        try? FileManager.default.createDirectory(at: outboxImagesDir, withIntermediateDirectories: true)
        var names: [String] = []
        for (idx, img) in images.enumerated() {
            let fileName = "\(messageID.uuidString.lowercased())-\(idx).\(img.ext)"
            let url = outboxImagesDir.appending(path: fileName)
            if img.isVideo, let srcURL = img.fileURL {
                try? FileManager.default.removeItem(at: url)
                if (try? FileManager.default.copyItem(at: srcURL, to: url)) != nil {
                    if let thumbData = img.thumbnail.jpegData(compressionQuality: 0.8) {
                        let thumbURL = outboxImagesDir.appending(path: "\(fileName).thumb.jpg")
                        try? thumbData.write(to: thumbURL, options: [.atomic, .completeFileProtection])
                    }
                    names.append(fileName)
                }
            } else if (try? img.data.write(to: url, options: [.atomic, .completeFileProtection])) != nil {
                names.append(fileName)
            }
        }
        return names
    }

    private func loadPersistedImages(_ fileNames: [String]) -> [PendingImageAttachment] {
        fileNames.compactMap { name in
            let url = outboxImagesDir.appending(path: name)
            let ext = url.pathExtension.isEmpty ? "jpg" : url.pathExtension.lowercased()
            if TranscriptTurn.isVideoPath(name) {
                guard FileManager.default.fileExists(atPath: url.path) else { return nil }
                let thumbURL = outboxImagesDir.appending(path: "\(name).thumb.jpg")
                let thumb = (try? Data(contentsOf: thumbURL)).flatMap { UIImage(data: $0) }
                    ?? PendingImageAttachment.fallbackVideoThumbnail()
                return PendingImageAttachment(
                    videoURL: url,
                    ext: ext,
                    mime: PendingImageAttachment.videoMime(forExtension: ext),
                    thumbnail: thumb,
                    duration: nil
                )
            }
            guard let data = try? Data(contentsOf: url), let image = UIImage(data: data) else { return nil }
            let mime = ext == "png" ? "image/png" : "image/jpeg"
            return PendingImageAttachment(data: data, ext: ext, mime: mime, thumbnail: image)
        }
    }

    private func deletePersistedImages(_ fileNames: [String]) {
        for name in fileNames where !name.isEmpty {
            try? FileManager.default.removeItem(at: outboxImagesDir.appending(path: name))
            try? FileManager.default.removeItem(at: outboxImagesDir.appending(path: "\(name).thumb.jpg"))
        }
    }

    private func savePersistedOutbox() {
        var entries: [PersistedOutgoingMessage] = []
        for (agentID, list) in outgoingMessages {
            for msg in list where msg.matchedTurnID == nil {
                switch msg.status {
                case .waitingForConnection, .queuedWhileBusy:
                    entries.append(PersistedOutgoingMessage(
                        id: msg.id,
                        agentID: agentID,
                        createdAt: msg.sentAt,
                        text: msg.rawText,
                        imageFileNames: msg.imageFileNames,
                        forceImmediate: msg.forceImmediate,
                        failedReason: nil,
                        uncertainDelivery: false
                    ))
                case .sending:
                    entries.append(PersistedOutgoingMessage(
                        id: msg.id,
                        agentID: agentID,
                        createdAt: msg.sentAt,
                        text: msg.rawText,
                        imageFileNames: msg.imageFileNames,
                        forceImmediate: msg.forceImmediate,
                        failedReason: "Interrupted before delivery could be confirmed.",
                        uncertainDelivery: true
                    ))
                case .failed(let reason, let uncertain):
                    entries.append(PersistedOutgoingMessage(
                        id: msg.id,
                        agentID: agentID,
                        createdAt: msg.sentAt,
                        text: msg.rawText,
                        imageFileNames: msg.imageFileNames,
                        forceImmediate: msg.forceImmediate,
                        failedReason: reason,
                        uncertainDelivery: uncertain
                    ))
                case .delivered:
                    break
                }
            }
        }
        if entries.isEmpty {
            try? FileManager.default.removeItem(at: outboxURL)
            return
        }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? FileManager.default.createDirectory(at: outboxURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: outboxURL, options: [.atomic, .completeFileProtection])
    }

    private func loadPersistedOutbox() {
        guard let data = try? Data(contentsOf: outboxURL),
              let entries = try? JSONDecoder().decode([PersistedOutgoingMessage].self, from: data) else {
            return
        }
        for entry in entries {
            let trimmed = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let pendingImgs = loadPersistedImages(entry.imageFileNames)
            guard !trimmed.isEmpty || !pendingImgs.isEmpty else { continue }
            let status: OutgoingMessageStatus
            if let reason = entry.failedReason {
                status = .failed(reason: reason, uncertain: entry.uncertainDelivery)
            } else {
                status = .waitingForConnection
            }
            let record = SentAgentMessage(
                id: entry.id,
                sentAt: entry.createdAt,
                text: trimmed,
                rawText: entry.text,
                pendingImages: pendingImgs,
                thumbnails: pendingImgs.map(\.thumbnail),
                videoFlags: pendingImgs.map(\.isVideo),
                localVideoURLs: pendingImgs.map(\.fileURL),
                imageFileNames: entry.imageFileNames,
                remotePaths: [],
                status: status,
                forceImmediate: entry.forceImmediate,
                baselineUserItemIDs: [],
                matchedTurnID: nil
            )
            outgoingMessages[entry.agentID, default: []].append(record)
        }
    }

    /// A message: the text as a paste (crewd brackets it when the terminal
    /// asks for that), then Enter on its own.
    func say(_ id: String, _ text: String) { connection.say(id, text) }
    func paste(_ id: String, _ text: String) { connection.paste(id, text) }
    func raw(_ id: String, _ bytes: [UInt8]) { connection.raw(id, bytes) }
    func interrupt(_ id: String) { connection.key(id, .escape) }
    func key(_ id: String, _ key: Key, _ modifiers: Modifiers = []) { connection.key(id, key, modifiers) }
    func character(_ id: String, _ scalar: Unicode.Scalar, _ modifiers: Modifiers = []) {
        connection.character(id, scalar, modifiers)
    }

    func restart(_ id: String) { connection.restart(id) }
    func close(_ id: String) { connection.close(id) }
    func rename(_ id: String, to name: String) { connection.rename(id, to: name) }

    func create(agent: String, directory: String, name: String = "", skipPermissions: Bool) async -> Result<String, CreateProblem> {
        await withCheckedContinuation { continuation in
            connection.create(agent: agent, directory: directory, name: name, skipPermissions: skipPermissions) {
                continuation.resume(returning: $0)
            }
        }
    }

    func complete(_ partial: String) async -> [String] {
        await withCheckedContinuation { continuation in
            connection.complete(partial) { continuation.resume(returning: $0) }
        }
    }

    func update(_ computer: Computer) { self.computer = computer }

    func sendFleetSnapshot(_ agents: [JSON]) { connection.sendFleetSnapshot(agents) }

    func sendFleetEvent(event: String, agent: JSON, prevState: String? = nil, prevPhase: String? = nil) {
        connection.sendFleetEvent(event: event, agent: agent, prevState: prevState, prevPhase: prevPhase)
    }
}

private final class Relay: @unchecked Sendable {
    var handler: ((String) -> Void)?
}

/// For a computer whose address can't be read: fails at once, saying why.
private final class Unreachable: Transport {
    let reason: String
    init(reason: String) { self.reason = reason }
    func start(onReceive: @escaping ([UInt8]) -> Void, onClose: @escaping (String?) -> Void) {
        let reason = self.reason
        DispatchQueue.main.async { onClose(reason) }
    }
    func send(_ bytes: [UInt8]) {}
    func close() {}
}
