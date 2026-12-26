#if canImport(Security) && canImport(CryptoKit)
import CrewKit
import CryptoKit
import Foundation
import NIOSSH
import Security

/// This device's ssh key: a P-256 key made in the Secure Enclave, so it
/// never leaves the device. Where there's no Secure Enclave (the
/// simulator), a software key in the keychain instead.
///
/// Built only on Apple's systems: Linux has no keychain.
public struct PhoneKey {
    public let privateKey: NIOSSHPrivateKey
    public let inSecureEnclave: Bool

    /// The line to add to `~/.ssh/authorized_keys`.
    public var authorizedKey: String { SSHKeys.authorizedKey(privateKey.publicKey) }
    public var fingerprint: String { SSHKeys.fingerprint(privateKey.publicKey) }

    /// The shell command that authorizes this key on a computer, restricted to
    /// running `crewd --stdio`.
    public var installCommand: String {
        SSHKeys.installCommand(for: authorizedKey)
    }

    /// The shell command that authorizes this key on a computer without
    /// command restrictions (for a full login).
    public var unrestrictedInstallCommand: String {
        SSHKeys.unrestrictedInstallCommand(for: authorizedKey)
    }

    public struct KeychainError: Error, CustomStringConvertible {
        public let status: OSStatus
        public var description: String {
            (SecCopyErrorMessageString(status, nil) as String?) ?? "Keychain error \(status)"
        }
    }

    private static let service = "Crew"
    private static let account = "phone-key"
    // The first byte of what's kept says which kind of key it is.
    private static let enclaveKind: UInt8 = 1
    private static let softwareKind: UInt8 = 2

    /// The key: made the first time, then read from the keychain.
    public static func load() throws -> PhoneKey {
        if let existing = try loadExisting() { return existing }
        let (key, stored) = try make()
        try write(stored)
        return key
    }

    /// Reads an existing phone key from the keychain without creating a new one.
    /// Used by the Share Extension so it never mints an unauthorized key.
    public static func loadExisting() throws -> PhoneKey? {
        guard let stored = try read(), let key = try? decode(stored) else { return nil }
        return key
    }

    private static func decode(_ stored: Data) throws -> PhoneKey {
        guard let kind = stored.first else { throw KeychainError(status: errSecDecode) }
        let body = stored.dropFirst()
        if kind == enclaveKind {
            let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: body)
            return PhoneKey(privateKey: NIOSSHPrivateKey(secureEnclaveP256Key: key), inSecureEnclave: true)
        }
        let key = try P256.Signing.PrivateKey(rawRepresentation: body)
        return PhoneKey(privateKey: NIOSSHPrivateKey(p256Key: key), inSecureEnclave: false)
    }

    private static func make() throws -> (PhoneKey, Data) {
        if SecureEnclave.isAvailable {
            var error: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(
                nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, &error) else {
                throw error!.takeRetainedValue() as Error
            }
            let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
            return (PhoneKey(privateKey: NIOSSHPrivateKey(secureEnclaveP256Key: key), inSecureEnclave: true),
                    Data([enclaveKind]) + key.dataRepresentation)
        }
        let key = P256.Signing.PrivateKey()
        return (PhoneKey(privateKey: NIOSSHPrivateKey(p256Key: key), inSecureEnclave: false),
                Data([softwareKind]) + key.rawRepresentation)
    }

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private static func read() throws -> Data? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        return result as? Data
    }

    private static func write(_ data: Data) throws {
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }
}
#endif
