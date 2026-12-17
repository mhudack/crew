import CrewSSH
import Foundation

/// A computer the phone connects to.
struct Computer: Codable, Identifiable, Hashable {
    var id: String = UUID().uuidString.lowercased()
    /// What it's called here, such as "Hetzner".
    var name: String
    /// `user@host` or `user@host:port`.
    var address: String
    /// The host key it presented the first time, pinned. Local only (never synced).
    var hostKey: String?

    var endpoint: SSHEndpoint? { SSHEndpoint(parsing: address) }

    var hostKeyFingerprint: String? { hostKey.map { SSHKeys.fingerprint(openSSH: $0) } }
}

/// The computers, kept in the app's defaults. (Nothing secret: the phone's
/// key is in the keychain, and host keys are public.)
enum ComputerStore {
    private static let key = "computers"

    static func load() -> [Computer] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let computers = try? JSONDecoder().decode([Computer].self, from: data) else { return [] }
        return computers
    }

    static func save(_ computers: [Computer]) {
        if let data = try? JSONEncoder().encode(computers) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

/// Which agent, on which computer.
struct AgentRef: Hashable {
    var computer: String
    var agent: String
}

/// Top-level navigation destinations pushed from the Home screen.
enum AppRoute: Hashable {
    case supervisor
    case agent(AgentRef)

    var agentRef: AgentRef? {
        if case .agent(let ref) = self { return ref }
        return nil
    }
}
