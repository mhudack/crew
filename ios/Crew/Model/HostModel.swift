import CrewKit
import CrewSSH
import Foundation
import Observation
import UIKit

/// Local record of an image-bearing message sent from this iPhone to an agent
/// session so the image appears immediately in Chat and stays bound to its
/// transcript turn even when the agent strips temp paths into inline blocks.
struct SentAgentMessage: Identifiable, Equatable {
    let id: UUID
    let sentAt: Date
    let text: String
    let thumbnails: [UIImage]
    var remotePaths: [String]
    var isUploading: Bool
    let baselineUserItemIDs: Set<String>
    var matchedTurnID: String?

    static func == (lhs: SentAgentMessage, rhs: SentAgentMessage) -> Bool {
        lhs.id == rhs.id &&
        lhs.remotePaths == rhs.remotePaths &&
        lhs.isUploading == rhs.isUploading &&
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
    /// Optimistic and turn-matched image messages sent from this phone, by agent id.
    private(set) var sentImageMessages: [String: [SentAgentMessage]] = [:]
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
                    self.reconcileSentImages(for: id)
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
    }

    var name: String { computer.name }

    func agent(_ id: String) -> Agent? { agents.first { $0.id == id } }

    func screen(_ id: String) -> Screen? { connection.screens[id] }

    func transcript(_ id: String) -> TranscriptState { transcripts[id] ?? TranscriptState() }

    var supportsTranscript: Bool { connection.welcome?.supportsTranscript == true }

    /// Calls `watcher` whenever agent `id`'s screen changes; nil stops.
    func watchScreen(_ id: String, _ watcher: (() -> Void)?) { screenWatchers[id] = watcher }

    func displayPath(_ path: String) -> String { connection.displayPath(path) }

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
        connection.connect()
    }

    func disconnect() {
        wantConnected = false
        retry?.cancel()
        activeInstaller?.cancel()
        activeInstaller = nil
        installProgress = nil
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
        agents = connection.agents
        recent = connection.recent
        if case .connected = state {
            failures = 0
            installError = nil
            installWhenMissing = false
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

    struct ImageUploadError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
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

    /// Sends text and/or images to an agent session, starting it first if needed.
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
        let record = SentAgentMessage(
            id: recordID,
            sentAt: Date(),
            text: trimmed,
            thumbnails: images.map(\.thumbnail),
            remotePaths: [],
            isUploading: true,
            baselineUserItemIDs: baselineIDs,
            matchedTurnID: nil
        )
        sentImageMessages[id, default: []].append(record)

        var uploadedPaths: [String] = []
        do {
            for (index, img) in images.enumerated() {
                if index > 0 {
                    connection.paste(id, " ")
                    try? await Task.sleep(for: .milliseconds(40))
                }
                let path = try await pasteImage(id, data: img.data, ext: img.ext)
                UploadedImageCache.shared.store(img.thumbnail, forRemotePath: path)
                uploadedPaths.append(path)
                updateSentRecord(id: recordID, forAgent: id) { $0.remotePaths = uploadedPaths }
                try? await Task.sleep(for: .milliseconds(90))
            }
            if !trimmed.isEmpty {
                connection.paste(id, " " + text)
                try? await Task.sleep(for: .milliseconds(60))
            }
            connection.key(id, .enter)
            updateSentRecord(id: recordID, forAgent: id) { $0.isUploading = false }
            reconcileSentImages(for: id)
        } catch {
            if var list = sentImageMessages[id] {
                list.removeAll { $0.id == recordID }
                sentImageMessages[id] = list
            }
            throw error
        }
    }

    func turnImageCacheKey(agentID: String, turnID: String) -> String {
        "\(computer.id):\(agentID):\(turnID)"
    }

    /// Pending image messages that haven't yet appeared as a user turn in the
    /// agent's transcript stream.
    func pendingSentImages(for agentID: String) -> [SentAgentMessage] {
        (sentImageMessages[agentID] ?? []).filter { $0.matchedTurnID == nil }
    }

    /// Resolves image paths and/or in-memory thumbnails to display alongside a
    /// transcript turn's user prompt.
    func resolvedTurnImages(for agentID: String, turn: TranscriptTurn) -> (paths: [String], directImages: [UIImage]) {
        if let matched = (sentImageMessages[agentID] ?? []).first(where: { $0.matchedTurnID == turn.id }) {
            return (matched.remotePaths, matched.thumbnails)
        }
        let persisted = UploadedImageCache.shared.paths(forTurnKey: turnImageCacheKey(agentID: agentID, turnID: turn.id))
        if !persisted.isEmpty {
            return (persisted, [])
        }
        return (turn.userImages, [])
    }

    private func updateSentRecord(id recordID: UUID, forAgent agentID: String, mutate: (inout SentAgentMessage) -> Void) {
        guard var list = sentImageMessages[agentID],
              let idx = list.firstIndex(where: { $0.id == recordID }) else { return }
        mutate(&list[idx])
        sentImageMessages[agentID] = list
    }

    private func reconcileSentImages(for agentID: String) {
        guard var list = sentImageMessages[agentID], !list.isEmpty else { return }
        let items = transcripts[agentID]?.items ?? []
        let turns = TranscriptTurn.group(items: items, agentIsWorking: false)
        var claimed = Set(list.compactMap(\.matchedTurnID))
        var changed = false

        for idx in list.indices where list[idx].matchedTurnID == nil {
            let record = list[idx]
            let recordBasenames = Set(record.remotePaths.map { URL(fileURLWithPath: $0).lastPathComponent })
            var matched: TranscriptTurn?

            // 1. Exact path match against parsed turn.userImages.
            if !recordBasenames.isEmpty {
                matched = turns.first { turn in
                    guard !claimed.contains(turn.id) else { return false }
                    return turn.userImages.contains { recordBasenames.contains(URL(fileURLWithPath: $0).lastPathComponent) }
                }
            }

            // 2. New user turn that arrived after this send (handles agents/older
            //    crewd builds whose transcript strips the temporary paste path).
            if matched == nil {
                let candidates = turns.filter { !claimed.contains($0.id) && !record.baselineUserItemIDs.contains($0.id) }
                if !record.text.isEmpty {
                    let expected = Self.normalizePrompt(record.text)
                    matched = candidates.first { turn in
                        guard let prompt = turn.userPrompt else { return false }
                        let norm = Self.normalizePrompt(prompt)
                        return norm == expected || norm.contains(expected)
                    }
                } else {
                    matched = candidates.first { turn in
                        let promptEmpty = (turn.userPrompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        return promptEmpty || !turn.userImages.isEmpty
                    }
                }
            }

            if let turn = matched {
                list[idx].matchedTurnID = turn.id
                claimed.insert(turn.id)
                changed = true
                if !record.remotePaths.isEmpty {
                    UploadedImageCache.shared.bindPaths(
                        record.remotePaths,
                        toTurnKey: turnImageCacheKey(agentID: agentID, turnID: turn.id)
                    )
                }
                // Also index thumbnails under any agent-rewritten image paths (e.g. Agy `.user_uploaded/...`).
                for (i, path) in turn.userImages.enumerated() where i < record.thumbnails.count && path != "image" {
                    UploadedImageCache.shared.store(record.thumbnails[i], forRemotePath: path)
                }
            }
        }

        if changed {
            sentImageMessages[agentID] = list
        }
    }

    private static func normalizePrompt(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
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
