import CrewKit
import Foundation
import Observation
import UIKit
import UserNotifications

/// Manages iOS push notifications: APNs device token registration with the Sync
/// Hub, local UNUserNotificationCenter fallback when connected to crewd, cross-path
/// deduplication by notification id, and tap routing back to the source agent.
@MainActor
@Observable
final class PushModel {
    static let shared = PushModel()

    private(set) var deviceTokenHex: String?
    private(set) var authorizationGranted = false

    @ObservationIgnored private weak var app: AppModel?
    @ObservationIgnored private weak var sync: SyncModel?
    @ObservationIgnored private var seenIDs: [String] = []
    @ObservationIgnored private var configured = false

    private init() {}

    func configure(app: AppModel, sync: SyncModel) {
        self.app = app
        self.sync = sync
        if !configured {
            configured = true
            app.onNotification = { [weak self] _, notification in
                self?.handleDaemonNotification(notification)
            }
        }
        syncRegistrationIfReady()
    }

    func requestPermissionAndRegister() {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            Task { @MainActor [weak self] in
                self?.authorizationGranted = granted
                if granted {
                    UIApplication.shared.registerForRemoteNotifications()
                }
            }
        }
    }

    func didRegister(deviceToken data: Data) {
        let hex = data.map { String(format: "%02x", $0) }.joined()
        guard !hex.isEmpty else { return }
        deviceTokenHex = hex
        syncRegistrationIfReady()
    }

    func syncRegistrationIfReady() {
        guard let token = deviceTokenHex, !token.isEmpty else { return }
        sync?.registerPushDevice(token: token, environment: Self.apnsEnvironment)
    }

    static var apnsEnvironment: String {
        #if DEBUG
        return "sandbox"
        #else
        return "production"
        #endif
    }

    /// Presents a local banner when a connected `crewd` emits a `notify` frame
    /// targeting the phone (deduplicated by `id` against APNs deliveries).
    func handleDaemonNotification(_ notification: CrewNotification) {
        let target = notification.target.lowercased()
        guard target == "all" || target == "phone" else { return }
        presentLocalIfNeeded(
            id: notification.id,
            title: notification.title,
            body: notification.body,
            agent: notification.from,
            agentId: notification.fromId,
            computer: notification.computer
        )
    }

    /// Triggered by the in-app Voice Supervisor's `notify_user` tool.
    func sendFromSupervisor(title: String, message: String, target: String) -> JSON {
        let cleanBody = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanBody.isEmpty else {
            return ["ok": false, "error": "Notification message is empty."]
        }
        guard cleanBody.count <= 500 else {
            return ["ok": false, "error": "Notification message is too long (max 500 characters)."]
        }
        let resolvedTarget = target.isEmpty ? "all" : target.lowercased()
        guard ["all", "desktop", "phone"].contains(resolvedTarget) else {
            return ["ok": false, "error": "Target must be 'all', 'desktop', or 'phone'."]
        }
        let resolvedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Crew Supervisor"
            : String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        let id = UUID().uuidString.lowercased()

        if resolvedTarget == "all" || resolvedTarget == "desktop" {
            // Relay through any connected crewd that supports `notify` so open desktop windows show it.
            if let host = app?.orderedHosts.first(where: { $0.state == .connected && $0.connection.welcome?.supportsNotify == true }) {
                host.connection.notify(title: resolvedTitle, body: cleanBody, target: resolvedTarget)
            }
        }
        if resolvedTarget == "all" || resolvedTarget == "phone" {
            presentLocalIfNeeded(id: id, title: resolvedTitle, body: cleanBody,
                                 agent: "Supervisor", agentId: "supervisor", computer: "")
            sync?.sendPushNotification(id: id, title: resolvedTitle, body: cleanBody, target: resolvedTarget,
                                       computer: nil, agent: "Supervisor", agentId: "supervisor")
        }
        return ["ok": true, "id": .string(id), "target": .string(resolvedTarget)]
    }

    func presentLocalIfNeeded(id: String, title: String, body: String,
                              agent: String, agentId: String, computer: String) {
        let resolvedId = id.isEmpty ? UUID().uuidString.lowercased() : id
        guard !seenIDs.contains(resolvedId) else { return }
        recordSeen(resolvedId)

        let content = UNMutableNotificationContent()
        content.title = title.isEmpty ? "Crew" : title
        content.body = body
        content.sound = .default
        var crewInfo: [String: String] = ["id": resolvedId]
        if !agent.isEmpty { crewInfo["agent"] = agent }
        if !agentId.isEmpty { crewInfo["agent_id"] = agentId }
        if !computer.isEmpty { crewInfo["computer"] = computer }
        content.userInfo = ["crew": crewInfo]

        let request = UNNotificationRequest(identifier: resolvedId, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    func shouldPresentForegroundNotification(id: String) -> Bool {
        if !id.isEmpty && seenIDs.contains(id) {
            return false
        }
        if !id.isEmpty {
            recordSeen(id)
        }
        return true
    }

    func handleTap(agentId: String, computer: String) {
        app?.focusFromNotification(agentId: agentId, computer: computer)
    }

    private func recordSeen(_ id: String) {
        seenIDs.append(id)
        if seenIDs.count > 200 {
            seenIDs.removeFirst(seenIDs.count - 200)
        }
    }
}

/// UIKit delegate bridging APNs token delivery and UNUserNotificationCenter
/// foreground/tap callbacks into SwiftUI's `CrewApp`.
final class CrewAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in
            PushModel.shared.didRegister(deviceToken: deviceToken)
        }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        // Expected on Simulator or when Push capability isn't provisioned; local notifications still work.
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let crewInfo = notification.request.content.userInfo["crew"] as? [AnyHashable: Any]
        let notifId = (crewInfo?["id"] as? String) ?? notification.request.identifier
        let isRemote = notification.request.trigger is UNPushNotificationTrigger
        Task { @MainActor in
            if isRemote {
                let show = PushModel.shared.shouldPresentForegroundNotification(id: notifId)
                completionHandler(show ? [.banner, .sound, .list] : [])
            } else {
                completionHandler([.banner, .sound, .list])
            }
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let crewInfo = response.notification.request.content.userInfo["crew"] as? [AnyHashable: Any]
        let agentId = (crewInfo?["agent_id"] as? String) ?? ""
        let computer = (crewInfo?["computer"] as? String) ?? ""
        Task { @MainActor in
            PushModel.shared.handleTap(agentId: agentId, computer: computer)
            completionHandler()
        }
    }
}
