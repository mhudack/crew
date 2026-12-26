#if canImport(Security)
import CrewKit
import Foundation
import Security

/// Reads and writes small Share Extension state (`ShareSnapshot` and last-used
/// `ShareDestination`) in the shared Keychain access group
/// (`$(AppIdentifierPrefix)com.hudack.crew`).
///
/// Both `Crew` and `CrewShare` declare `$(AppIdentifierPrefix)com.hudack.crew`
/// as entry #0 in `keychain-access-groups`, so omitting `kSecAttrAccessGroup`
/// writes to that shared group and searches across it automatically for any
/// signing team without requiring a portal App Group.
public enum ShareKeychainStore {
    private static let service = "Crew"
    private static let snapshotAccount = "share-snapshot"
    private static let lastDestinationAccount = "share-last-destination"

    public static func saveSnapshot(_ snapshot: ShareSnapshot) {
        guard let data = snapshot.encoded() else { return }
        write(data, account: snapshotAccount)
    }

    public static func loadSnapshot() -> ShareSnapshot? {
        guard let data = read(account: snapshotAccount) else { return nil }
        return ShareSnapshot.decoded(data)
    }

    public static func saveLastDestination(_ destination: ShareDestination) {
        guard let data = try? JSONEncoder().encode(destination) else { return }
        write(data, account: lastDestinationAccount)
    }

    public static func loadLastDestination() -> ShareDestination? {
        guard let data = read(account: lastDestinationAccount) else { return nil }
        return try? JSONDecoder().decode(ShareDestination.self, from: data)
    }

    private static func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private static func read(account: String) -> Data? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    private static func write(_ data: Data, account: String) {
        let deleteQuery = baseQuery(account: account)
        SecItemDelete(deleteQuery as CFDictionary)
        var addQuery = baseQuery(account: account)
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(addQuery as CFDictionary, nil)
    }
}
#endif
