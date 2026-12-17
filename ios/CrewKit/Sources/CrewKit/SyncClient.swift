import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A computer entry in the hub's synced directory (docs/sync.md).
/// Unknown JSON fields are preserved across read-modify-write cycles so older
/// and newer clients stay forward-compatible.
public struct DirectoryComputer: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var address: String
    public var extra: [String: JSON]

    public init(id: String, name: String, address: String, extra: [String: JSON] = [:]) {
        self.id = id
        self.name = name
        self.address = address
        self.extra = extra
    }

    private struct DynamicKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    private static let knownKeys: Set<String> = ["id", "name", "address"]

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicKey.self)
        id = try container.decode(String.self, forKey: DynamicKey(stringValue: "id")!)
        name = try container.decode(String.self, forKey: DynamicKey(stringValue: "name")!)
        address = try container.decode(String.self, forKey: DynamicKey(stringValue: "address")!)

        var extra: [String: JSON] = [:]
        for key in container.allKeys where !Self.knownKeys.contains(key.stringValue) {
            extra[key.stringValue] = try container.decode(JSON.self, forKey: key)
        }
        self.extra = extra
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: DynamicKey.self)
        for (key, value) in extra where !Self.knownKeys.contains(key) {
            if let codingKey = DynamicKey(stringValue: key) {
                try container.encode(value, forKey: codingKey)
            }
        }
        try container.encode(id, forKey: DynamicKey(stringValue: "id")!)
        try container.encode(name, forKey: DynamicKey(stringValue: "name")!)
        try container.encode(address, forKey: DynamicKey(stringValue: "address")!)
    }
}

/// The versioned computer directory stored by the sync hub.
public struct Directory: Codable, Equatable, Sendable {
    public var version: Int
    public var computers: [DirectoryComputer]

    public init(version: Int = 0, computers: [DirectoryComputer] = []) {
        self.version = version
        self.computers = computers
    }
}

/// The versioned desktop + iOS configuration bundle stored by the sync hub.
public struct SyncedConfig: Codable, Equatable, Sendable {
    public var version: Int
    public var config: JSON

    public init(version: Int = 0, config: JSON = ["desktop": [:], "ios": [:]]) {
        self.version = version
        self.config = config
    }

    public var desktop: JSON { config["desktop"].object != nil ? config["desktop"] : [:] }
    public var ios: JSON { config["ios"].object != nil ? config["ios"] : [:] }
}

/// The bearer token and account email returned by `POST /v1/auth/exchange`.
public struct AuthExchangeResult: Codable, Equatable, Sendable {
    public var token: String
    public var email: String

    public init(token: String, email: String) {
        self.token = token
        self.email = email
    }
}

/// Result returned by `POST /v1/notify` on the Crew Sync Hub.
public struct PushNotifyResult: Codable, Equatable, Sendable {
    public var ok: Bool
    public var id: String?
    public var deduplicated: Bool?
    public var sent: Int?
    public var delivered: Int?
    public var failed: Int?
    public var pruned: Int?
    public var devices: Int?
    public var apnsConfigured: Bool?

    enum CodingKeys: String, CodingKey {
        case ok, id, deduplicated, sent, delivered, failed, pruned, devices
        case apnsConfigured = "apns_configured"
    }

    public init(ok: Bool, id: String? = nil, deduplicated: Bool? = nil,
                sent: Int? = nil, delivered: Int? = nil, failed: Int? = nil,
                pruned: Int? = nil, devices: Int? = nil, apnsConfigured: Bool? = nil) {
        self.ok = ok
        self.id = id
        self.deduplicated = deduplicated
        self.sent = sent
        self.delivered = delivered
        self.failed = failed
        self.pruned = pruned
        self.devices = devices
        self.apnsConfigured = apnsConfigured
    }

    public var sentCount: Int { sent ?? delivered ?? 0 }
}

public enum SyncError: Error, Equatable, Sendable, LocalizedError {
    case missingToken
    case unauthorized
    case conflict(Directory)
    case configConflict(SyncedConfig)
    case httpError(status: Int, message: String)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .missingToken:
            return "Not signed in to a sync hub."
        case .unauthorized:
            return "Sync session expired or was revoked. Sign in again."
        case .conflict:
            return "The computer list changed on another device."
        case .configConflict:
            return "Configuration changed on another device."
        case .httpError(let status, let message):
            return message.isEmpty ? "The sync hub returned HTTP \(status)." : "The sync hub returned HTTP \(status): \(message)"
        case .invalidResponse(let message):
            return message
        }
    }
}

/// HTTP client for the Crew sync hub (docs/sync.md).
public struct SyncClient: Sendable {
    public typealias HTTPTransport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    public let hubURL: URL
    public let token: String?
    private let transport: HTTPTransport

    public init(hubURL: URL, token: String? = nil, transport: @escaping HTTPTransport = SyncClient.defaultTransport) {
        self.hubURL = Self.normalizeBaseURL(hubURL)
        if let token, !token.isEmpty {
            self.token = token
        } else {
            self.token = nil
        }
        self.transport = transport
    }

    /// Strips trailing slashes so endpoint paths always join cleanly.
    public static func normalizeBaseURL(_ url: URL) -> URL {
        var string = url.absoluteString
        while string.hasSuffix("/") {
            string.removeLast()
        }
        return URL(string: string) ?? url
    }

    /// Parses user-entered hub URL text, defaulting to `https://` when no
    /// scheme is typed and stripping trailing slashes.
    public static func parseHubURL(_ raw: String) -> URL? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !trimmed.contains("://") {
            trimmed = "https://" + trimmed
        }
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }

    public static let defaultTransport: HTTPTransport = { request in
        try await withCheckedThrowingContinuation { continuation in
            let task = URLSession.shared.dataTask(with: request) { data, response, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let http = response as? HTTPURLResponse else {
                    continuation.resume(throwing: SyncError.invalidResponse("The sync hub didn't return an HTTP response."))
                    return
                }
                continuation.resume(returning: (data ?? Data(), http))
            }
            task.resume()
        }
    }

    // MARK: Auth

    /// Browser sign-in URL for Cloudflare Access (`GET /auth/login`).
    public func loginURL(redirectURI: String, state: String) -> URL {
        let base = endpointURL("/auth/login")
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return base
        }
        components.queryItems = [
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "state", value: state),
        ]
        return components.url ?? base
    }

    /// Exchanges a short-lived one-time code from `/auth/login` for a bearer token.
    public func exchangeCode(_ code: String, label: String) async throws -> AuthExchangeResult {
        var request = makeRequest(path: "/v1/auth/exchange", method: "POST", authenticated: false)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: String] = ["code": code, "label": label]
        request.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await transport(request)
        switch response.statusCode {
        case 200:
            return try decode(AuthExchangeResult.self, from: data)
        case 401:
            throw SyncError.unauthorized
        default:
            throw SyncError.httpError(status: response.statusCode, message: Self.errorMessage(from: data))
        }
    }

    /// Best-effort revocation of the current bearer token.
    public func logout() async {
        guard token != nil else { return }
        let request = makeRequest(path: "/v1/auth/logout", method: "POST", authenticated: true)
        _ = try? await transport(request)
    }

    // MARK: Directory

    /// Reads the current versioned directory (`GET /v1/directory`).
    public func fetchDirectory() async throws -> Directory {
        guard token != nil else { throw SyncError.missingToken }
        let request = makeRequest(path: "/v1/directory", method: "GET", authenticated: true)
        let (data, response) = try await transport(request)
        switch response.statusCode {
        case 200:
            return try decode(Directory.self, from: data)
        case 401:
            throw SyncError.unauthorized
        default:
            throw SyncError.httpError(status: response.statusCode, message: Self.errorMessage(from: data))
        }
    }

    /// Writes the directory with optimistic concurrency (`PUT /v1/directory`).
    public func putDirectory(_ directory: Directory) async throws -> Directory {
        guard token != nil else { throw SyncError.missingToken }
        var request = makeRequest(path: "/v1/directory", method: "PUT", authenticated: true)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(directory)

        let (data, response) = try await transport(request)
        switch response.statusCode {
        case 200:
            return try decode(Directory.self, from: data)
        case 409:
            let latest = try decode(Directory.self, from: data)
            throw SyncError.conflict(latest)
        case 401:
            throw SyncError.unauthorized
        default:
            throw SyncError.httpError(status: response.statusCode, message: Self.errorMessage(from: data))
        }
    }

    /// Applies `apply` to the computer list and writes it back, automatically
    /// re-applying on `409 Conflict` up to `maxRetries` times.
    public func mutateDirectory(
        initial: Directory,
        apply: @Sendable ([DirectoryComputer]) -> [DirectoryComputer],
        maxRetries: Int = 3
    ) async throws -> Directory {
        var current = initial
        let attempts = max(0, maxRetries)
        for attempt in 0...attempts {
            let candidate = Directory(version: current.version, computers: apply(current.computers))
            do {
                return try await putDirectory(candidate)
            } catch SyncError.conflict(let latest) {
                current = latest
                if attempt == attempts {
                    throw SyncError.conflict(latest)
                }
            }
        }
        throw SyncError.conflict(current)
    }

    // MARK: Config

    /// Reads the current versioned config bundle (`GET /v1/config`).
    public func fetchConfig() async throws -> SyncedConfig {
        guard token != nil else { throw SyncError.missingToken }
        let request = makeRequest(path: "/v1/config", method: "GET", authenticated: true)
        let (data, response) = try await transport(request)
        switch response.statusCode {
        case 200:
            return try decode(SyncedConfig.self, from: data)
        case 401:
            throw SyncError.unauthorized
        default:
            throw SyncError.httpError(status: response.statusCode, message: Self.errorMessage(from: data))
        }
    }

    /// Writes the config bundle with optimistic concurrency (`PUT /v1/config`).
    public func putConfig(_ synced: SyncedConfig) async throws -> SyncedConfig {
        guard token != nil else { throw SyncError.missingToken }
        var request = makeRequest(path: "/v1/config", method: "PUT", authenticated: true)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(synced)

        let (data, response) = try await transport(request)
        switch response.statusCode {
        case 200:
            return try decode(SyncedConfig.self, from: data)
        case 409:
            let latest = try decode(SyncedConfig.self, from: data)
            throw SyncError.configConflict(latest)
        case 401:
            throw SyncError.unauthorized
        default:
            throw SyncError.httpError(status: response.statusCode, message: Self.errorMessage(from: data))
        }
    }

    /// Applies `apply` to the config bundle and writes it back, automatically
    /// retrying on `409 Conflict` up to `maxRetries` times.
    public func mutateConfig(
        initial: SyncedConfig,
        apply: @Sendable (JSON) -> JSON,
        maxRetries: Int = 3
    ) async throws -> SyncedConfig {
        var current = initial
        let attempts = max(0, maxRetries)
        for attempt in 0...attempts {
            let candidate = SyncedConfig(version: current.version, config: apply(current.config))
            do {
                return try await putConfig(candidate)
            } catch SyncError.configConflict(let latest) {
                current = latest
                if attempt == attempts {
                    throw SyncError.configConflict(latest)
                }
            }
        }
        throw SyncError.configConflict(current)
    }

    // MARK: Push Notifications

    /// Registers an APNs device token for this account (`PUT /v1/push/devices`).
    public func registerPushDevice(deviceToken: String, environment: String = "production", label: String = "") async throws {
        guard token != nil else { throw SyncError.missingToken }
        var request = makeRequest(path: "/v1/push/devices", method: "PUT", authenticated: true)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: String] = [
            "platform": "ios",
            "device_token": deviceToken,
            "environment": environment,
            "label": label,
        ]
        request.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await transport(request)
        switch response.statusCode {
        case 200:
            return
        case 401:
            throw SyncError.unauthorized
        default:
            throw SyncError.httpError(status: response.statusCode, message: Self.errorMessage(from: data))
        }
    }

    /// Best-effort unregistration of an APNs device token (`DELETE /v1/push/devices`).
    public func unregisterPushDevice(deviceToken: String) async {
        guard token != nil, !deviceToken.isEmpty else { return }
        var request = makeRequest(path: "/v1/push/devices", method: "DELETE", authenticated: true)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(["device_token": deviceToken])
        _ = try? await transport(request)
    }

    /// Sends a push notification to registered mobile devices (`POST /v1/notify`).
    public func sendNotification(
        id: String? = nil,
        title: String,
        body: String,
        target: String = "all",
        computer: String? = nil,
        agent: String? = nil,
        agentId: String? = nil
    ) async throws -> PushNotifyResult {
        guard token != nil else { throw SyncError.missingToken }
        var request = makeRequest(path: "/v1/notify", method: "POST", authenticated: true)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var payload: [String: String] = [
            "title": title,
            "body": body,
            "target": target,
        ]
        if let id, !id.isEmpty { payload["id"] = id }
        if let computer, !computer.isEmpty { payload["computer"] = computer }
        if let agent, !agent.isEmpty { payload["agent"] = agent }
        if let agentId, !agentId.isEmpty { payload["agent_id"] = agentId }
        request.httpBody = try JSONEncoder().encode(payload)

        let (data, response) = try await transport(request)
        switch response.statusCode {
        case 200:
            return try decode(PushNotifyResult.self, from: data)
        case 401:
            throw SyncError.unauthorized
        default:
            throw SyncError.httpError(status: response.statusCode, message: Self.errorMessage(from: data))
        }
    }

    // MARK: Helpers

    private func endpointURL(_ path: String) -> URL {
        URL(string: hubURL.absoluteString + path) ?? hubURL.appendingPathComponent(path)
    }

    private func makeRequest(path: String, method: String, authenticated: Bool) -> URLRequest {
        var request = URLRequest(url: endpointURL(path))
        request.httpMethod = method
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if authenticated, let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw SyncError.invalidResponse("Couldn't read the sync hub's response: \(error.localizedDescription)")
        }
    }

    private static func errorMessage(from data: Data) -> String {
        if let json = try? JSON.parse(data), let message = json["error"].string, !message.isEmpty {
            return message
        }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count > 200 {
            return String(text.prefix(199)) + "\u{2026}"
        }
        return text
    }
}
