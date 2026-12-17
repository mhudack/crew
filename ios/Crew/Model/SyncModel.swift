import AuthenticationServices
import CrewKit
import Foundation
import Observation
import Security
import UIKit

/// Keeps the phone's computer list in sync with a Crew hub (docs/sync.md).
@MainActor
@Observable
final class SyncModel {
    static let callbackScheme = "crew"
    static let redirectURI = "crew://auth"
    static let pollInterval: Duration = .seconds(180)

    var hubURLText: String
    private(set) var isSignedIn: Bool
    private(set) var email: String
    private(set) var isSyncing = false
    private(set) var isAuthenticating = false
    private(set) var lastSyncedAt: Date?
    private(set) var lastError: String?
    private(set) var pushRegisteredAt: Date?
    private(set) var pushRegistrationError: String?
    private(set) var remoteDirectory: Directory?
    private(set) var remoteConfig: SyncedConfig?

    @ObservationIgnored private weak var app: AppModel?
    @ObservationIgnored weak var config: ConfigModel?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var mutationTask: Task<Void, Never>?
    @ObservationIgnored private var pendingMutations: [@Sendable ([DirectoryComputer]) -> [DirectoryComputer]] = []
    @ObservationIgnored private var configMutationTask: Task<Void, Never>?
    @ObservationIgnored private var pendingConfigMutations: [@Sendable (JSON) -> JSON] = []
    @ObservationIgnored private var lastPollAttempt: Date?
    @ObservationIgnored private var authSession: ASWebAuthenticationSession?
    @ObservationIgnored private var authContext: WebAuthPresentationContext?
    @ObservationIgnored private var pendingPushToken: (token: String, environment: String)?
    @ObservationIgnored private var registeredPushToken: String?
    @ObservationIgnored private var registeredPushHubURL: String?

    init(app: AppModel) {
        self.app = app
        hubURLText = SyncStore.hubURL
        email = SyncStore.email
        remoteDirectory = SyncStore.loadDirectory()
        remoteConfig = SyncStore.loadConfig()
        isSignedIn = SyncClient.parseHubURL(SyncStore.hubURL) != nil && SyncStore.loadToken() != nil
    }

    var parsedHubURL: URL? { SyncClient.parseHubURL(hubURLText) }

    /// True when signed in to a brand-new empty hub while this phone already
    /// has local computers ready to upload.
    var canUploadExisting: Bool {
        guard isSignedIn, let remote = remoteDirectory, let app else { return false }
        return remote.version == 0 && remote.computers.isEmpty && !app.computers.isEmpty
    }

    private var client: SyncClient? {
        guard let url = SyncClient.parseHubURL(SyncStore.hubURL),
              let token = SyncStore.loadToken() else {
            return nil
        }
        return SyncClient(hubURL: url, token: token)
    }

    // MARK: Auth

    func signInWithBrowser() {
        guard !isAuthenticating else { return }
        guard let url = SyncClient.parseHubURL(hubURLText) else {
            lastError = "Enter a valid hub URL, such as https://hub.example.com."
            return
        }
        hubURLText = url.absoluteString
        SyncStore.hubURL = url.absoluteString

        let state = Self.randomState()
        let loginURL = SyncClient(hubURL: url).loginURL(redirectURI: Self.redirectURI, state: state)
        isAuthenticating = true
        lastError = nil

        let context = WebAuthPresentationContext()
        let session = ASWebAuthenticationSession(url: loginURL, callbackURLScheme: Self.callbackScheme) { [weak self] callbackURL, error in
            Task { @MainActor [weak self] in
                self?.handleAuthCallback(hubURL: url, expectedState: state, callbackURL: callbackURL, error: error)
            }
        }
        session.presentationContextProvider = context
        session.prefersEphemeralWebBrowserSession = false

        authContext = context
        authSession = session
        if !session.start() {
            authSession = nil
            authContext = nil
            isAuthenticating = false
            lastError = "Couldn't open the browser to sign in."
        }
    }

    private func handleAuthCallback(hubURL: URL, expectedState: String, callbackURL: URL?, error: Error?) {
        authSession = nil
        authContext = nil

        if let error {
            isAuthenticating = false
            if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                return
            }
            lastError = error.localizedDescription
            return
        }

        guard let callbackURL,
              let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false) else {
            isAuthenticating = false
            lastError = "Sign-in didn't return a valid callback URL."
            return
        }

        let items = components.queryItems ?? []
        if let err = items.first(where: { $0.name == "error" })?.value, !err.isEmpty {
            isAuthenticating = false
            lastError = err
            return
        }

        let returnedState = items.first(where: { $0.name == "state" })?.value
        guard returnedState == expectedState else {
            isAuthenticating = false
            lastError = "Sign-in state didn't match. Try again."
            return
        }

        guard let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
            isAuthenticating = false
            lastError = "Sign-in didn't include an exchange code."
            return
        }

        let label = UIDevice.current.name
        Task { [weak self] in
            guard let self else { return }
            defer { self.isAuthenticating = false }
            do {
                let result = try await SyncClient(hubURL: hubURL).exchangeCode(code, label: label)
                guard SyncStore.saveToken(result.token) else {
                    self.lastError = "The keychain didn't accept the sync token."
                    return
                }
                SyncStore.hubURL = hubURL.absoluteString
                SyncStore.email = result.email
                SyncStore.saveDirectory(nil)
                SyncStore.saveConfig(nil)
                self.hubURLText = hubURL.absoluteString
                self.email = result.email
                self.remoteDirectory = nil
                self.remoteConfig = nil
                self.isSignedIn = true
                self.lastError = nil
                self.becameActive(force: true)
            } catch {
                self.lastError = error.localizedDescription
            }
        }
    }

    /// Connects directly with a pasted bearer token (for v0 bootstrap).
    func connectWithToken(_ rawToken: String) {
        guard let url = SyncClient.parseHubURL(hubURLText) else {
            lastError = "Enter a valid hub URL, such as https://hub.example.com."
            return
        }
        let token = SyncStore.cleanToken(rawToken)
        guard !token.isEmpty else {
            lastError = "Paste a bearer token."
            return
        }
        guard SyncStore.saveToken(token) else {
            lastError = "The keychain didn't accept the sync token."
            return
        }
        hubURLText = url.absoluteString
        SyncStore.hubURL = url.absoluteString
        SyncStore.email = ""
        SyncStore.saveDirectory(nil)
        SyncStore.saveConfig(nil)
        email = ""
        remoteDirectory = nil
        remoteConfig = nil
        isSignedIn = true
        lastError = nil
        becameActive(force: true)
    }

    func signOut() {
        pollTask?.cancel()
        pollTask = nil
        mutationTask?.cancel()
        mutationTask = nil
        pendingMutations.removeAll()
        configMutationTask?.cancel()
        configMutationTask = nil
        pendingConfigMutations.removeAll()

        let existingClient = client
        let tokenToUnregister = registeredPushToken ?? pendingPushToken?.token
        registeredPushToken = nil
        registeredPushHubURL = nil
        pushRegisteredAt = nil
        pushRegistrationError = nil
        SyncStore.deleteToken()
        SyncStore.email = ""
        SyncStore.saveDirectory(nil)
        SyncStore.saveConfig(nil)

        isSignedIn = false
        email = ""
        remoteDirectory = nil
        remoteConfig = nil
        lastSyncedAt = nil
        lastError = nil

        if let existingClient {
            Task {
                if let tokenToUnregister {
                    await existingClient.unregisterPushDevice(deviceToken: tokenToUnregister)
                }
                await existingClient.logout()
            }
        }
    }

    // MARK: Polling & Reconciliation

    func becameActive(force: Bool = false) {
        guard isSignedIn else { return }
        flushPushDeviceRegistration()
        if !force, pollTask != nil, let last = lastPollAttempt, Date().timeIntervalSince(last) < 2 {
            return
        }
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            await self?.syncNow()
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                guard !Task.isCancelled, let self, self.isSignedIn else { break }
                await self.syncNow()
            }
        }
    }

    func wentToBackground() {
        pollTask?.cancel()
        pollTask = nil
    }

    func syncNow() async {
        guard isSignedIn, let client else { return }
        guard !isSyncing, mutationTask == nil else { return }

        lastPollAttempt = Date()
        isSyncing = true
        defer { isSyncing = false }

        await flushPushDeviceRegistrationAsync(force: false)

        do {
            let directory = try await client.fetchDirectory()
            applyRemoteDirectory(directory)
            // Config sync is best-effort so older hubs without /v1/config stay usable.
            if configMutationTask == nil, let fetchedConfig = try? await client.fetchConfig() {
                applyRemoteConfig(fetchedConfig)
            }
            lastSyncedAt = Date()
            lastError = nil
        } catch SyncError.unauthorized {
            lastError = SyncError.unauthorized.localizedDescription
            pollTask?.cancel()
            pollTask = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func applyRemoteDirectory(_ directory: Directory) {
        remoteDirectory = directory
        SyncStore.saveDirectory(directory)
        guard let app else { return }
        // Don't wipe pre-existing local computers when signing into an empty
        // hub; offer "Upload existing computers" instead.
        if directory.version == 0 && directory.computers.isEmpty && !app.computers.isEmpty {
            return
        }
        app.reconcile(directory.computers)
    }

    private func applyRemoteConfig(_ synced: SyncedConfig) {
        remoteConfig = synced
        SyncStore.saveConfig(synced)
        config?.applySynced(synced)
    }

    func enqueueConfigMutation(_ transform: @escaping @Sendable (JSON) -> JSON) {
        guard isSignedIn else { return }
        pendingConfigMutations.append(transform)
        if configMutationTask == nil {
            configMutationTask = Task { [weak self] in
                await self?.drainConfigMutations()
            }
        }
    }

    private func drainConfigMutations() async {
        defer { configMutationTask = nil }
        while !pendingConfigMutations.isEmpty {
            guard isSignedIn, let client else {
                pendingConfigMutations.removeAll()
                return
            }
            let batch = pendingConfigMutations
            pendingConfigMutations.removeAll()
            do {
                let initial: SyncedConfig
                if let remoteConfig {
                    initial = remoteConfig
                } else {
                    initial = try await client.fetchConfig()
                }
                let updated = try await client.mutateConfig(initial: initial) { current in
                    batch.reduce(current) { cfg, transform in transform(cfg) }
                }
                remoteConfig = updated
                SyncStore.saveConfig(updated)
                if pendingConfigMutations.isEmpty {
                    config?.applySynced(updated)
                }
            } catch SyncError.configConflict(let latest) {
                applyRemoteConfig(latest)
            } catch {
                // Keep local flat file intact; next sync will reconcile.
            }
        }
    }

    // MARK: Push Notifications

    func registerPushDevice(token: String, environment: String, force: Bool = false) {
        pendingPushToken = (token, environment)
        flushPushDeviceRegistration(force: force)
    }

    func flushPushDeviceRegistration(force: Bool = false) {
        Task { [weak self] in
            await self?.flushPushDeviceRegistrationAsync(force: force)
        }
    }

    @discardableResult
    func flushPushDeviceRegistrationAsync(force: Bool = false) async -> Bool {
        guard isSignedIn, let client, let pending = pendingPushToken else { return false }
        if !force && registeredPushToken == pending.token && registeredPushHubURL == SyncStore.hubURL {
            return true
        }
        let label = UIDevice.current.name
        do {
            try await client.registerPushDevice(
                deviceToken: pending.token,
                environment: pending.environment,
                label: label
            )
            registeredPushToken = pending.token
            registeredPushHubURL = SyncStore.hubURL
            pushRegisteredAt = Date()
            pushRegistrationError = nil
            return true
        } catch {
            pushRegistrationError = error.localizedDescription
            return false
        }
    }

    func sendTestPush() async -> String {
        guard isSignedIn, let client else {
            return "Sign in to Sync first."
        }
        PushModel.shared.syncRegistrationIfReady(force: true)
        if pendingPushToken != nil {
            _ = await flushPushDeviceRegistrationAsync(force: true)
        }
        do {
            let result = try await client.sendNotification(
                title: "Crew Test Push",
                body: "Push notifications from \(parsedHubURL?.host ?? "hub") are working.",
                target: "phone"
            )
            if result.apnsConfigured == false {
                return "Hub APNs secrets are not configured."
            }
            if result.sentCount > 0 {
                return "Sent to \(result.sentCount) device\(result.sentCount == 1 ? "" : "s")."
            }
            if let failed = result.failed, failed > 0 {
                return "APNs rejected delivery (\(failed) failed)."
            }
            if result.devices == 0 {
                return "No iOS devices registered on hub yet."
            }
            return "Hub accepted notification (0 sent)."
        } catch {
            return "Test push failed: \(error.localizedDescription)"
        }
    }

    func sendPushNotification(
        id: String,
        title: String,
        body: String,
        target: String,
        computer: String?,
        agent: String?,
        agentId: String?
    ) {
        guard isSignedIn, let client else { return }
        Task {
            _ = try? await client.sendNotification(
                id: id,
                title: title,
                body: body,
                target: target,
                computer: computer,
                agent: agent,
                agentId: agentId
            )
        }
    }

    // MARK: Mutations

    func uploadExistingComputers() {
        guard isSignedIn, let client, let app, !app.computers.isEmpty else { return }
        let localEntries = app.computers.map {
            DirectoryComputer(id: $0.id, name: $0.name, address: $0.address)
        }
        let initial = remoteDirectory ?? Directory()

        Task { [weak self] in
            guard let self else { return }
            self.isSyncing = true
            defer { self.isSyncing = false }
            do {
                let updated = try await client.mutateDirectory(initial: initial) { current in
                    var merged = current
                    var seenIDs = Set(current.map(\.id))
                    var seenAddresses = Set(current.map(\.address))
                    for entry in localEntries where !seenIDs.contains(entry.id) && !seenAddresses.contains(entry.address) {
                        merged.append(entry)
                        seenIDs.insert(entry.id)
                        seenAddresses.insert(entry.address)
                    }
                    return merged
                }
                self.applyRemoteDirectory(updated)
                self.lastSyncedAt = Date()
                self.lastError = nil
            } catch SyncError.unauthorized {
                self.lastError = SyncError.unauthorized.localizedDescription
                self.pollTask?.cancel()
                self.pollTask = nil
            } catch {
                self.lastError = error.localizedDescription
            }
        }
    }

    func enqueueMutation(_ transform: @escaping @Sendable ([DirectoryComputer]) -> [DirectoryComputer]) {
        guard isSignedIn, !canUploadExisting else { return }
        pendingMutations.append(transform)
        if mutationTask == nil {
            mutationTask = Task { [weak self] in
                await self?.drainMutations()
            }
        }
    }

    private func drainMutations() async {
        defer { mutationTask = nil }
        while !pendingMutations.isEmpty {
            guard isSignedIn, let client else {
                pendingMutations.removeAll()
                return
            }
            let batch = pendingMutations
            pendingMutations.removeAll()

            isSyncing = true
            do {
                let initial: Directory
                if let remoteDirectory {
                    initial = remoteDirectory
                } else {
                    initial = try await client.fetchDirectory()
                }
                let updated = try await client.mutateDirectory(initial: initial) { current in
                    batch.reduce(current) { list, transform in transform(list) }
                }
                remoteDirectory = updated
                SyncStore.saveDirectory(updated)
                lastSyncedAt = Date()
                lastError = nil
                if pendingMutations.isEmpty {
                    app?.reconcile(updated.computers)
                }
            } catch SyncError.unauthorized {
                lastError = SyncError.unauthorized.localizedDescription
                pollTask?.cancel()
                pollTask = nil
                pendingMutations.removeAll()
            } catch SyncError.conflict(let latest) {
                applyRemoteDirectory(latest)
                lastError = SyncError.conflict(latest).localizedDescription
            } catch {
                lastError = error.localizedDescription
            }
            isSyncing = false
        }
    }

    private static func randomState() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        return UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }
}

@MainActor
private final class WebAuthPresentationContext: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        if let keyWindow = activeScene?.windows.first(where: { $0.isKeyWindow }) {
            return keyWindow
        }
        if let firstWindow = activeScene?.windows.first {
            return firstWindow
        }
        if let activeScene {
            return UIWindow(windowScene: activeScene)
        }
        return ASPresentationAnchor()
    }
}
