import CrewKit
import CrewSSH
import Foundation
import Observation
import UIKit

/// Manages the iOS Share Extension lifecycle: loads cached computers/agents
/// immediately from the shared Keychain, pre-warms SSH connections in the
/// background so live sessions refresh and sending is fast, and uploads images
/// and/or messages directly to the chosen agent or Supervisor.
@MainActor
@Observable
final class ShareSessionModel {
    private(set) var snapshot: ShareSnapshot
    private(set) var lastDestination: ShareDestination?
    var selectedDestination: ShareDestination?
    var images: [SharedImageItem] = []
    var message: String = ""
    var searchQuery: String = ""

    private(set) var isLoadingAttachments = true
    private(set) var isSending = false
    private(set) var sendStatus: String?
    private(set) var didSend = false
    var errorMessage: String?
    private(set) var missingSetupReason: String?
    private(set) var connectionStates: [String: Connection.State] = [:]

    @ObservationIgnored private let phoneKey: PhoneKey?
    @ObservationIgnored private var connections: [String: Connection] = [:]
    @ObservationIgnored private var receivedSessions: Set<String> = []
    @ObservationIgnored private var streamWaiters: [String: CheckedContinuation<Void, Never>] = [:]
    @ObservationIgnored private var stateWaiters: [String: [UUID: CheckedContinuation<Void, Never>]] = [:]

    init() {
        let loadedSnapshot = ShareKeychainStore.loadSnapshot() ?? ShareSnapshot()
        self.snapshot = loadedSnapshot
        let last = ShareKeychainStore.loadLastDestination()
        self.lastDestination = last.flatMap { loadedSnapshot.contains($0) ? $0 : nil }

        var loadedKey: PhoneKey?
        var keyErr: String?
        do {
            loadedKey = try PhoneKey.loadExisting()
        } catch {
            keyErr = String(describing: error)
        }
        self.phoneKey = loadedKey

        if let keyErr {
            self.missingSetupReason = "Couldn't read Crew's SSH key (\(keyErr)). Open Crew and try again."
        } else if loadedKey == nil || loadedSnapshot.computers.isEmpty {
            self.missingSetupReason = "Open Crew first and connect a computer so your agents appear here."
        } else if loadedSnapshot.agents.isEmpty && loadedSnapshot.resolvedSupervisorPrimary != nil {
            // Only Supervisor is known right now; pre-select it while live agents load.
            self.selectedDestination = .supervisor
        }
    }

    var isMissingSetup: Bool { missingSetupReason != nil }

    var hasContentToSend: Bool {
        !images.isEmpty || !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canSend: Bool {
        !isMissingSetup && !isLoadingAttachments && !isSending && !didSend && selectedDestination != nil && hasContentToSend
    }

    var isAnyComputerConnecting: Bool {
        connectionStates.values.contains { $0 == .connecting }
    }

    var connectedComputerCount: Int {
        connectionStates.values.filter { $0 == .connected }.count
    }

    var filteredAgents: [ShareAgent] {
        snapshot.filteredAgents(matching: searchQuery)
    }

    var showsSupervisor: Bool {
        snapshot.supervisorMatches(query: searchQuery)
    }

    var selectedDestinationTitle: String? {
        guard let dest = selectedDestination else { return nil }
        switch dest {
        case .supervisor:
            return "Supervisor"
        case .agent(let computerID, let agentID):
            return snapshot.agent(computerID: computerID, agentID: agentID)?.name ?? "Agent"
        }
    }

    var selectedDestinationSubtitle: String? {
        guard let dest = selectedDestination else { return nil }
        switch dest {
        case .supervisor:
            return snapshot.resolvedSupervisorPrimary?.name
        case .agent(let computerID, let agentID):
            return snapshot.agent(computerID: computerID, agentID: agentID)?.computerName
        }
    }

    func removeImage(_ item: SharedImageItem) {
        images.removeAll { $0.id == item.id }
    }

    /// Loads shared attachments off the main thread and begins pre-warming SSH
    /// connections to the saved computers in parallel.
    func start(extensionItems: [NSExtensionItem]) {
        startConnecting()
        Task { @MainActor [weak self] in
            let payload = await ShareImageProcessor.extract(from: extensionItems)
            guard let self else { return }
            self.images = payload.images
            if self.message.isEmpty && !payload.suggestedText.isEmpty {
                self.message = payload.suggestedText
            }
            self.isLoadingAttachments = false
            if !self.hasContentToSend {
                self.errorMessage = "Nothing shareable was found in this item."
            }
        }
    }

    func disconnectAll() {
        for conn in connections.values {
            conn.disconnect()
        }
        connections.removeAll()
        resumeAllWaiters()
    }

    // MARK: SSH Pre-warming

    private func startConnecting() {
        guard let phoneKey, !snapshot.computers.isEmpty else { return }
        for computer in snapshot.computers {
            guard connections[computer.id] == nil else { continue }
            let conn = makeConnection(for: computer, key: phoneKey)
            connections[computer.id] = conn
            connectionStates[computer.id] = .connecting
            conn.connect()
        }
    }

    private func makeConnection(for computer: ShareComputer, key: PhoneKey) -> Connection {
        let pin = HostKeyPin(computer.hostKey) { _ in }
        let connection = Connection(queue: .main) {
            if let endpoint = SSHEndpoint(parsing: computer.address) {
                return SSHTransport(endpoint: endpoint, key: key.privateKey, checkHostKey: pin.check)
            }
            return InvalidAddressTransport(reason: "\(computer.address) isn't a valid SSH address.")
        }
        let computerID = computer.id
        connection.onChange = { [weak self, weak connection] in
            MainActor.assumeIsolated {
                guard let self, let connection else { return }
                self.handleConnectionChange(computerID: computerID, connection: connection)
            }
        }
        connection.onStream = { [weak self] entries, _, seen in
            MainActor.assumeIsolated {
                guard let self else { return }
                var confirmed = Set(seen)
                for entry in entries {
                    if let key = entry["key"].string, !key.isEmpty {
                        confirmed.insert(key)
                    }
                }
                for key in confirmed {
                    if let waiter = self.streamWaiters.removeValue(forKey: key) {
                        waiter.resume()
                    }
                }
            }
        }
        return connection
    }

    private func handleConnectionChange(computerID: String, connection: Connection) {
        connectionStates[computerID] = connection.state
        if connection.state == .connected {
            let live = connection.agents
            if !live.isEmpty || receivedSessions.contains(computerID) {
                receivedSessions.insert(computerID)
                snapshot = snapshot.mergingLiveAgents(live, forComputerID: computerID) {
                    connection.displayPath($0)
                }
                // Keep selection valid if an agent disappeared.
                if let sel = selectedDestination, !snapshot.contains(sel) {
                    selectedDestination = nil
                }
            }
        }
        resumeStateWaiters(for: computerID)
    }

    private func resumeStateWaiters(for computerID: String) {
        guard let waiters = stateWaiters.removeValue(forKey: computerID) else { return }
        for waiter in waiters.values {
            waiter.resume()
        }
    }

    private func resumeAllWaiters() {
        let allState = stateWaiters.values.flatMap { $0.values }
        stateWaiters.removeAll()
        for waiter in allState { waiter.resume() }

        let allStream = streamWaiters.values
        streamWaiters.removeAll()
        for waiter in allStream { waiter.resume() }
    }

    private func waitForConnectionEvent(computerID: String, timeoutSeconds: Double) async {
        let waiterID = UUID()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            stateWaiters[computerID, default: [:]][waiterID] = continuation
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                if let pending = self?.stateWaiters[computerID]?.removeValue(forKey: waiterID) {
                    pending.resume()
                }
            }
        }
    }

    private func ensureConnected(to computer: ShareComputer) async throws -> Connection {
        guard let phoneKey else {
            throw ShareSendError("Crew's SSH key isn't available.")
        }
        let conn: Connection
        if let existing = connections[computer.id] {
            conn = existing
        } else {
            conn = makeConnection(for: computer, key: phoneKey)
            connections[computer.id] = conn
        }

        if conn.state != .connected && conn.state != .connecting {
            connectionStates[computer.id] = .connecting
            conn.connect()
        }

        let deadline = Date().addingTimeInterval(15)
        while conn.state == .connecting && Date() < deadline {
            sendStatus = "Connecting to \(computer.name)…"
            let remaining = max(0.2, deadline.timeIntervalSinceNow)
            await waitForConnectionEvent(computerID: computer.id, timeoutSeconds: min(remaining, 1.5))
        }

        switch conn.state {
        case .connected:
            return conn
        case .incompatible:
            throw ShareSendError("crewd on \(computer.name) is an incompatible version. Update it in Crew.")
        case .failed(let reason):
            throw ShareSendError(reason ?? "Couldn't connect to \(computer.name).")
        case .connecting, .disconnected:
            throw ShareSendError("Timed out connecting to \(computer.name).")
        }
    }

    // MARK: Sending

    func send() async -> Bool {
        guard let destination = selectedDestination else {
            errorMessage = "Choose an agent or Supervisor first."
            return false
        }
        guard hasContentToSend else {
            errorMessage = "Add a message or screenshot to send."
            return false
        }
        guard !isSending else { return false }

        isSending = true
        errorMessage = nil
        sendStatus = "Connecting…"

        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let pendingImages = images

        do {
            switch destination {
            case .supervisor:
                try await sendToSupervisor(text: trimmed, images: pendingImages)
            case .agent(let computerID, let agentID):
                try await sendToAgent(computerID: computerID, agentID: agentID, text: trimmed, images: pendingImages)
            }

            ShareKeychainStore.saveLastDestination(destination)
            lastDestination = destination
            isSending = false
            sendStatus = "Sent"
            didSend = true
            let haptic = UINotificationFeedbackGenerator()
            haptic.notificationOccurred(.success)
            return true
        } catch {
            isSending = false
            sendStatus = nil
            errorMessage = error.localizedDescription
            let haptic = UINotificationFeedbackGenerator()
            haptic.notificationOccurred(.error)
            return false
        }
    }

    private func sendToSupervisor(text: String, images: [SharedImageItem]) async throws {
        guard let primary = snapshot.resolvedSupervisorPrimary else {
            throw ShareSendError("No primary computer is configured for the Supervisor.")
        }
        let conn = try await ensureConnected(to: primary)
        guard conn.welcome?.supportsStream == true else {
            throw ShareSendError("Update crewd on \(primary.name) to message the Supervisor.")
        }
        if !images.isEmpty {
            let hasVideos = images.contains(where: \.isVideo)
            if hasVideos && conn.welcome?.supportsUploadMedia != true {
                throw ShareSendError("Update crewd on \(primary.name) to send videos to the Supervisor.")
            }
            if !hasVideos && conn.welcome?.supportsUploadImage != true && conn.welcome?.supportsUploadMedia != true {
                throw ShareSendError("Update crewd on \(primary.name) to send images to the Supervisor.")
            }
        }

        var uploaded: [(path: String, mime: String)] = []
        for (idx, item) in images.enumerated() {
            let noun = item.isVideo ? "video" : "image"
            let base = images.count > 1
                ? "Uploading \(noun) \(idx + 1) of \(images.count)"
                : "Uploading \(noun)"
            sendStatus = "\(base)…"
            let path = try await uploadMedia(on: conn, item: item, pasteToAgent: nil) { [weak self] frac in
                guard item.isVideo else { return }
                let pct = Int((frac * 100).rounded())
                self?.sendStatus = "\(base)… \(pct)%"
            }
            uploaded.append((path: path, mime: item.mime))
        }

        sendStatus = "Sending to Supervisor…"
        var entry: [String: JSON] = ["kind": "you", "text": .string(text)]
        if !uploaded.isEmpty {
            entry["images"] = .array(uploaded.map {
                ["path": .string($0.path), "mime": .string($0.mime)]
            })
        }
        let device = snapshot.supervisorDevice.isEmpty
            ? String(UUID().uuidString.prefix(8)).lowercased()
            : snapshot.supervisorDevice
        var tempStream = SupervisorStream()
        guard let posted = tempStream.post(entry, device: device),
              let postKey = posted["key"].string, !postKey.isEmpty else {
            throw ShareSendError("Couldn't prepare message for the Supervisor.")
        }

        await postToStreamAndWait(on: conn, entry: posted, key: postKey, timeoutSeconds: 2.0)
    }

    private func sendToAgent(
        computerID: String,
        agentID: String,
        text: String,
        images: [SharedImageItem]
    ) async throws {
        guard let computer = snapshot.computer(id: computerID) else {
            throw ShareSendError("That computer is no longer in your Crew list.")
        }
        let conn = try await ensureConnected(to: computer)
        if !images.isEmpty {
            let hasVideos = images.contains(where: \.isVideo)
            if hasVideos && conn.welcome?.supportsUploadMedia != true {
                throw ShareSendError("Update crewd on \(computer.name) to upload videos.")
            }
            if !hasVideos && conn.welcome?.supportsPasteImage != true && conn.welcome?.supportsUploadMedia != true {
                throw ShareSendError("Update crewd on \(computer.name) to upload images.")
            }
        }

        // Wait briefly for the initial `sessions` frame after `welcome` so we
        // know whether the agent is running or needs to be started first.
        let sessionsDeadline = Date().addingTimeInterval(3.0)
        while conn.agents.isEmpty && conn.state == .connected && Date() < sessionsDeadline {
            await waitForConnectionEvent(computerID: computer.id, timeoutSeconds: 0.5)
        }

        guard let liveAgent = conn.agents.first(where: { $0.id == agentID }) else {
            throw ShareSendError("That agent is no longer running on \(computer.name).")
        }

        if !liveAgent.running {
            sendStatus = "Starting \(liveAgent.name)…"
            conn.attach(agentID, rows: 50, columns: 100)
            conn.detach(agentID)
            let startDeadline = Date().addingTimeInterval(3.5)
            while conn.agents.first(where: { $0.id == agentID })?.running != true && Date() < startDeadline {
                try? await Task.sleep(for: .milliseconds(75))
            }
            guard conn.agents.first(where: { $0.id == agentID })?.running == true else {
                throw ShareSendError("\(liveAgent.name) didn't finish starting in time. Try again in a moment.")
            }
        }

        if !images.isEmpty {
            for (idx, item) in images.enumerated() {
                let noun = item.isVideo ? "video" : "image"
                let base = images.count > 1
                    ? "Uploading \(noun) \(idx + 1) of \(images.count)"
                    : "Uploading \(noun)"
                sendStatus = "\(base)…"
                if idx > 0 {
                    conn.paste(agentID, " ")
                    try? await Task.sleep(for: .milliseconds(40))
                }
                _ = try await uploadMedia(on: conn, item: item, pasteToAgent: agentID) { [weak self] frac in
                    guard item.isVideo else { return }
                    let pct = Int((frac * 100).rounded())
                    self?.sendStatus = "\(base)… \(pct)%"
                }
                try? await Task.sleep(for: .milliseconds(90))
            }
            sendStatus = "Sending to \(liveAgent.name)…"
            if !text.isEmpty {
                conn.paste(agentID, " " + text)
                try? await Task.sleep(for: .milliseconds(60))
            }
            conn.key(agentID, .enter)
        } else {
            sendStatus = "Sending to \(liveAgent.name)…"
            conn.say(agentID, text)
        }

        // Deterministic FIFO flush: wait for a tiny RPC reply (or brief flush)
        // so crewd has processed the preceding input frames before we disconnect.
        await flushAgentFrames(on: conn, agentID: agentID)
    }

    private func uploadMedia(
        on conn: Connection,
        item: SharedImageItem,
        pasteToAgent agentID: String?,
        onProgress: (@MainActor (Double) -> Void)? = nil
    ) async throws -> String {
        let progressBridge: ((Double) -> Void)? = onProgress.map { callback in
            { frac in
                Task { @MainActor in
                    callback(frac)
                }
            }
        }
        if item.isVideo {
            if let fileURL = item.fileURL {
                return try await withCheckedThrowingContinuation { continuation in
                    conn.uploadMedia(fileURL: fileURL, ext: item.ext, pasteToAgent: agentID, progress: progressBridge) { path, error in
                        if let path {
                            continuation.resume(returning: path)
                        } else {
                            continuation.resume(throwing: ShareSendError(error ?? "Couldn't upload video."))
                        }
                    }
                }
            }
            return try await withCheckedThrowingContinuation { continuation in
                conn.uploadMedia(data: item.data, ext: item.ext, pasteToAgent: agentID, progress: progressBridge) { path, error in
                    if let path {
                        continuation.resume(returning: path)
                    } else {
                        continuation.resume(throwing: ShareSendError(error ?? "Couldn't upload video."))
                    }
                }
            }
        }
        if let agentID {
            return try await pasteImage(on: conn, agentID: agentID, data: item.data, ext: item.ext)
        }
        return try await uploadImage(on: conn, data: item.data, ext: item.ext)
    }

    private func pasteImage(on conn: Connection, agentID: String, data: Data, ext: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            conn.pasteImage(agentID, data: data, ext: ext) { path, error in
                if let path {
                    continuation.resume(returning: path)
                } else {
                    continuation.resume(throwing: ShareSendError(error ?? "Couldn't upload image."))
                }
            }
        }
    }

    private func uploadImage(on conn: Connection, data: Data, ext: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            conn.uploadImage(data: data, ext: ext) { path, error in
                if let path {
                    continuation.resume(returning: path)
                } else {
                    continuation.resume(throwing: ShareSendError(error ?? "Couldn't upload image."))
                }
            }
        }
    }

    private func postToStreamAndWait(
        on conn: Connection,
        entry: JSON,
        key: String,
        timeoutSeconds: Double
    ) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            streamWaiters[key] = continuation
            conn.postToStream([entry])
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                if let pending = self?.streamWaiters.removeValue(forKey: key) {
                    pending.resume()
                }
            }
        }
    }

    private func flushAgentFrames(on conn: Connection, agentID: String) async {
        guard conn.welcome?.supportsPeek == true else {
            try? await Task.sleep(for: .milliseconds(300))
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            var resumed = false
            let finish: @MainActor () -> Void = {
                guard !resumed else { return }
                resumed = true
                continuation.resume()
            }
            conn.peek(agentID, lines: 1) { _ in
                MainActor.assumeIsolated { finish() }
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2.0))
                finish()
            }
        }
    }
}

private struct ShareSendError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private final class InvalidAddressTransport: Transport {
    let reason: String
    init(reason: String) { self.reason = reason }
    func start(onReceive: @escaping ([UInt8]) -> Void, onClose: @escaping (String?) -> Void) {
        let reason = self.reason
        DispatchQueue.main.async { onClose(reason) }
    }
    func send(_ bytes: [UInt8]) {}
    func close() {}
}
