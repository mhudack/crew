@testable import CrewKit
@testable import CrewSSH
import Crypto
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import NIOSSH
import XCTest

final class SyncTests: XCTestCase {
    // MARK: Welcome & remote command

    func testWelcomeDecodesId() {
        let withId = Welcome(["t": "welcome", "v": 1, "version": "0.5.0", "id": "550e8400-e29b-41d4-a716-446655440000",
                              "host": "mini", "home": "/home/mike"])
        XCTAssertEqual(withId.version, 1)
        XCTAssertEqual(withId.crewdVersion, "0.5.0")
        XCTAssertEqual(withId.id, "550e8400-e29b-41d4-a716-446655440000")
        XCTAssertEqual(withId.host, "mini")
        XCTAssertEqual(withId.home, "/home/mike")

        // Older crewds omit "id"; it must default to empty string.
        let legacy = Welcome(["t": "welcome", "v": 1, "version": "0.4.0", "host": "old", "home": "/home/old"])
        XCTAssertEqual(legacy.id, "")
        XCTAssertEqual(legacy.host, "old")
    }

    func testRemoteCommandIncludesMacOSCrewAppPath() {
        XCTAssertEqual(
            crewdRemoteCommand,
            #"sh -c 'p=$("${SHELL:-sh}" -lc env </dev/null 2>/dev/null | sed -n "s/^PATH=//p" | tail -n 1); [ -n "$p" ] && PATH=$p; PATH="$HOME/.local/bin:/Applications/Crew.app/Contents/MacOS:$PATH"; export PATH; exec crewd --stdio'"#
        )
    }

    // MARK: Directory Codable round-trip

    func testDirectoryRoundTripsUnknownFields() throws {
        let rawJSON = """
        {
          "version": 4,
          "computers": [
            {
              "id": "comp-1",
              "name": "Mini PC",
              "address": "mike@mini.tail8ec48c.ts.net",
              "push": { "enabled": true, "debounce": 5 },
              "tags": ["home", "linux"],
              "note": null,
              "futureFlag": false
            }
          ]
        }
        """

        var directory = try JSONDecoder().decode(Directory.self, from: Data(rawJSON.utf8))
        XCTAssertEqual(directory.version, 4)
        XCTAssertEqual(directory.computers.count, 1)
        XCTAssertEqual(directory.computers[0].id, "comp-1")
        XCTAssertEqual(directory.computers[0].name, "Mini PC")
        XCTAssertEqual(directory.computers[0].address, "mike@mini.tail8ec48c.ts.net")
        XCTAssertEqual(directory.computers[0].extra["push"], .object(["enabled": .bool(true), "debounce": .number(5)]))
        XCTAssertEqual(directory.computers[0].extra["tags"], .array([.string("home"), .string("linux")]))
        XCTAssertEqual(directory.computers[0].extra["note"], .null)
        XCTAssertEqual(directory.computers[0].extra["futureFlag"], .bool(false))

        // Mutate a known field and verify unknown fields survive re-encoding.
        directory.computers[0].name = "Office Mini"
        let encoded = try JSONEncoder().encode(directory)
        let roundTripped = try JSONDecoder().decode(Directory.self, from: encoded)
        XCTAssertEqual(roundTripped, directory)

        let parsed = try JSON.parse(encoded)
        let first = parsed["computers"][0]
        XCTAssertEqual(first["name"].string, "Office Mini")
        XCTAssertEqual(first["push"]["enabled"].bool, true)
        XCTAssertEqual(first["push"]["debounce"].int, 5)
        XCTAssertEqual(first["tags"].array, [.string("home"), .string("linux")])
        XCTAssertTrue(first.contains("note"))
        XCTAssertTrue(first["note"].isNull)
        XCTAssertEqual(first["futureFlag"].bool, false)
    }

    // MARK: Hub URL normalization & login URL

    func testHubURLNormalizationAndLoginURL() {
        XCTAssertEqual(SyncClient.parseHubURL("  hub.example.com/  ")?.absoluteString, "https://hub.example.com")
        XCTAssertEqual(SyncClient.parseHubURL("https://hub.example.com///")?.absoluteString, "https://hub.example.com")
        XCTAssertEqual(SyncClient.parseHubURL("http://127.0.0.1:8787/")?.absoluteString, "http://127.0.0.1:8787")
        XCTAssertNil(SyncClient.parseHubURL(""))
        XCTAssertNil(SyncClient.parseHubURL("   "))
        XCTAssertNil(SyncClient.parseHubURL("ftp://hub.example.com"))

        let client = SyncClient(hubURL: URL(string: "https://hub.example.com///")!)
        XCTAssertEqual(client.hubURL.absoluteString, "https://hub.example.com")

        let loginURL = client.loginURL(redirectURI: "crew://auth", state: "abc123")
        let components = URLComponents(url: loginURL, resolvingAgainstBaseURL: false)
        XCTAssertEqual(components?.scheme, "https")
        XCTAssertEqual(components?.host, "hub.example.com")
        XCTAssertEqual(components?.path, "/auth/login")
        XCTAssertEqual(components?.queryItems?.first(where: { $0.name == "redirect_uri" })?.value, "crew://auth")
        XCTAssertEqual(components?.queryItems?.first(where: { $0.name == "state" })?.value, "abc123")
    }

    // MARK: SyncClient HTTP operations

    func testFetchDirectory() async throws {
        let mock = MockHTTP([
            .json(200, #"{"version":2,"computers":[{"id":"a","name":"Mac","address":"mike@mac.ts.net","extraKey":42}]}"#),
        ])
        let client = SyncClient(hubURL: URL(string: "https://hub.example.com/")!, token: "tok-123", transport: mock.transport)
        let dir = try await client.fetchDirectory()

        XCTAssertEqual(dir.version, 2)
        XCTAssertEqual(dir.computers.count, 1)
        XCTAssertEqual(dir.computers[0].id, "a")
        XCTAssertEqual(dir.computers[0].extra["extraKey"], .number(42))

        XCTAssertEqual(mock.requests.count, 1)
        XCTAssertEqual(mock.requests[0].httpMethod, "GET")
        XCTAssertEqual(mock.requests[0].url?.absoluteString, "https://hub.example.com/v1/directory")
        XCTAssertEqual(mock.requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer tok-123")
    }

    func testFetchDirectoryUnauthorizedAndMissingToken() async {
        let noToken = SyncClient(hubURL: URL(string: "https://hub.example.com")!, token: nil, transport: MockHTTP([]).transport)
        do {
            _ = try await noToken.fetchDirectory()
            XCTFail("Expected missingToken")
        } catch let error as SyncError {
            XCTAssertEqual(error, .missingToken)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let mock = MockHTTP([.json(401, #"{"error":"invalid token"}"#)])
        let client = SyncClient(hubURL: URL(string: "https://hub.example.com")!, token: "bad", transport: mock.transport)
        do {
            _ = try await client.fetchDirectory()
            XCTFail("Expected unauthorized")
        } catch let error as SyncError {
            XCTAssertEqual(error, .unauthorized)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testPutDirectorySuccessAndConflict() async throws {
        let input = Directory(version: 1, computers: [DirectoryComputer(id: "1", name: "Mini", address: "m@mini")])
        let mock = MockHTTP([
            .json(200, #"{"version":2,"computers":[{"id":"1","name":"Mini","address":"m@mini"}]}"#),
            .json(409, #"{"version":3,"computers":[{"id":"1","name":"Mini","address":"m@mini"},{"id":"2","name":"Box","address":"m@box"}]}"#),
        ])
        let client = SyncClient(hubURL: URL(string: "https://hub.example.com")!, token: "tok", transport: mock.transport)

        let updated = try await client.putDirectory(input)
        XCTAssertEqual(updated.version, 2)
        XCTAssertEqual(mock.requests[0].httpMethod, "PUT")
        XCTAssertEqual(mock.requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer tok")

        do {
            _ = try await client.putDirectory(input)
            XCTFail("Expected conflict")
        } catch SyncError.conflict(let latest) {
            XCTAssertEqual(latest.version, 3)
            XCTAssertEqual(latest.computers.map(\.id), ["1", "2"])
        }
    }

    func testMutateDirectoryRetriesOnConflictAndPreservesRemoteChanges() async throws {
        let mock = MockHTTP([
            // First PUT conflicts: server already has version 2 with "remote-box" and unknown field.
            .json(409, #"{"version":2,"computers":[{"id":"remote","name":"Remote","address":"u@remote","keep":true}]}"#),
            // Second PUT succeeds at version 3.
            .json(200, #"{"version":3,"computers":[{"id":"remote","name":"Remote","address":"u@remote","keep":true},{"id":"local","name":"Phone Added","address":"u@local"}]}"#),
        ])
        let client = SyncClient(hubURL: URL(string: "https://hub.example.com")!, token: "tok", transport: mock.transport)

        let initial = Directory(version: 1, computers: [])
        let added = DirectoryComputer(id: "local", name: "Phone Added", address: "u@local")
        let result = try await client.mutateDirectory(initial: initial) { list in
            list + [added]
        }

        XCTAssertEqual(result.version, 3)
        XCTAssertEqual(result.computers.map(\.id), ["remote", "local"])
        XCTAssertEqual(result.computers[0].extra["keep"], .bool(true))
        XCTAssertEqual(mock.requests.count, 2)

        // Verify the second PUT sent version 2 with both computers and the unknown field preserved.
        let secondBody = try XCTUnwrap(mock.requests[1].httpBody)
        let sentSecond = try JSONDecoder().decode(Directory.self, from: secondBody)
        XCTAssertEqual(sentSecond.version, 2)
        XCTAssertEqual(sentSecond.computers.map(\.id), ["remote", "local"])
        XCTAssertEqual(sentSecond.computers[0].extra["keep"], .bool(true))
    }

    func testMutateDirectoryExhaustsRetries() async {
        let conflict = MockHTTP.Response.json(409, #"{"version":9,"computers":[]}"#)
        let mock = MockHTTP([conflict, conflict, conflict])
        let client = SyncClient(hubURL: URL(string: "https://hub.example.com")!, token: "tok", transport: mock.transport)

        do {
            _ = try await client.mutateDirectory(initial: Directory(version: 1, computers: []), apply: { $0 }, maxRetries: 2)
            XCTFail("Expected conflict after retries")
        } catch SyncError.conflict(let latest) {
            XCTAssertEqual(latest.version, 9)
            XCTAssertEqual(mock.requests.count, 3)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testExchangeCodeAndLogout() async throws {
        let mock = MockHTTP([
            .json(200, #"{"token":"new-bearer-token","email":"mike@example.com"}"#),
            .json(200, #"{"ok":true}"#),
        ])
        let unauthed = SyncClient(hubURL: URL(string: "https://hub.example.com/")!, transport: mock.transport)
        let auth = try await unauthed.exchangeCode("one-time-code", label: "Mike's iPhone")
        XCTAssertEqual(auth, AuthExchangeResult(token: "new-bearer-token", email: "mike@example.com"))

        XCTAssertEqual(mock.requests[0].httpMethod, "POST")
        XCTAssertEqual(mock.requests[0].url?.absoluteString, "https://hub.example.com/v1/auth/exchange")
        XCTAssertNil(mock.requests[0].value(forHTTPHeaderField: "Authorization"))
        let exchangeBody = try JSON.parse(try XCTUnwrap(mock.requests[0].httpBody))
        XCTAssertEqual(exchangeBody["code"].string, "one-time-code")
        XCTAssertEqual(exchangeBody["label"].string, "Mike's iPhone")

        let authed = SyncClient(hubURL: URL(string: "https://hub.example.com")!, token: auth.token, transport: mock.transport)
        await authed.logout()
        XCTAssertEqual(mock.requests[1].httpMethod, "POST")
        XCTAssertEqual(mock.requests[1].url?.absoluteString, "https://hub.example.com/v1/auth/logout")
        XCTAssertEqual(mock.requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer new-bearer-token")
    }

    // MARK: SSHKeys install command formatting

    func testSSHCrewdInstallerCommandAndEmptyBundle() {
        let fresh = SSHCrewdInstaller.remoteCommand(replace: false)
        XCTAssertTrue(fresh.contains("tar xzf -"))
        XCTAssertTrue(fresh.contains("exec sh crewd/install.sh'"))
        XCTAssertFalse(fresh.contains("replace"))

        let replace = SSHCrewdInstaller.remoteCommand(replace: true)
        XCTAssertTrue(replace.contains("exec sh crewd/install.sh replace'"))

        let exp = expectation(description: "empty bundle fails cleanly")
        let installer = SSHCrewdInstaller()
        let key = NIOSSHPrivateKey(p256Key: P256.Signing.PrivateKey())
        installer.install(
            endpoint: SSHEndpoint(host: "127.0.0.1", port: 22, user: "dev"),
            key: key,
            bundle: Data(),
            checkHostKey: { _ in true },
            onProgress: { _ in },
            completion: { result in
                if case .failure(.missingBundle) = result {
                    exp.fulfill()
                }
            }
        )
        wait(for: [exp], timeout: 2)
    }

    func testInstallCommandsFormatting() throws {
        let key = NIOSSHPrivateKey(p256Key: P256.Signing.PrivateKey()).publicKey
        let authorizedKey = SSHKeys.authorizedKey(key)

        let restricted = SSHKeys.installCommand(for: authorizedKey)
        let expectedRestricted = "mkdir -p ~/.ssh && chmod 700 ~/.ssh && echo 'restrict,command=\"sh -lc '\\''PATH=$HOME/.local/bin:/Applications/Crew.app/Contents/MacOS:$PATH exec crewd --stdio'\\''\" \(authorizedKey)' >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
        XCTAssertEqual(restricted, expectedRestricted)

        let unrestricted = SSHKeys.unrestrictedInstallCommand(for: authorizedKey)
        XCTAssertEqual(
            unrestricted,
            "mkdir -p ~/.ssh && chmod 700 ~/.ssh && echo '\(authorizedKey)' >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
        )

        #if os(macOS) || os(Linux)
        // Execute the restricted command in a real POSIX shell and verify
        // ~/.ssh/authorized_keys receives the exact unescaped line and permissions.
        let tempHome = FileManager.default.temporaryDirectory.appendingPathComponent("crew-key-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", restricted]
        process.environment = ["HOME": tempHome.path, "PATH": "/usr/bin:/bin"]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)

        let sshDir = tempHome.appendingPathComponent(".ssh")
        let authFile = sshDir.appendingPathComponent("authorized_keys")
        let contents = try String(contentsOf: authFile, encoding: .utf8)
        XCTAssertEqual(
            contents,
            "restrict,command=\"sh -lc 'PATH=$HOME/.local/bin:/Applications/Crew.app/Contents/MacOS:$PATH exec crewd --stdio'\" \(authorizedKey)\n"
        )

        let dirPerms = try FileManager.default.attributesOfItem(atPath: sshDir.path)[.posixPermissions] as? Int
        let filePerms = try FileManager.default.attributesOfItem(atPath: authFile.path)[.posixPermissions] as? Int
        XCTAssertEqual(dirPerms, 0o700)
        XCTAssertEqual(filePerms, 0o600)
        #endif
    }

    // MARK: Config sync and flat files

    func testFlatConfigStoreAndValidation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("crew-cfg-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = FlatConfigStore(directory: dir)
        XCTAssertEqual(store.read(target: "ios")["display"]["fontSize"].int, 13)
        XCTAssertEqual(store.read(target: "desktop")["display"]["fontSize"].int, 14)

        let res = CrewConfig.handleRequest(
            action: "set", target: "ios", key: "display.fontSize", value: .number(16),
            desktop: store.read(target: "desktop"), ios: store.read(target: "ios")
        )
        XCTAssertEqual(res.response["ok"], true)
        XCTAssertNotNil(res.updatedIos)
        XCTAssertTrue(store.write(target: "ios", doc: res.updatedIos!))
        XCTAssertEqual(store.read(target: "ios")["display"]["fontSize"].int, 16)

        // Unknown keys preserved, invalid values rejected.
        let custom = CrewConfig.handleRequest(
            action: "set", target: "ios", key: "custom.flag", value: .bool(true),
            desktop: store.read(target: "desktop"), ios: store.read(target: "ios")
        )
        XCTAssertEqual(custom.response["ok"], true)
        XCTAssertEqual(custom.updatedIos?["custom"]["flag"], true)
        XCTAssertEqual(custom.updatedIos?["display"]["fontSize"].int, 16)

        let bad = CrewConfig.handleRequest(
            action: "set", target: "ios", key: "display.fontSize", value: .number(99),
            desktop: store.read(target: "desktop"), ios: store.read(target: "ios")
        )
        XCTAssertEqual(bad.response["ok"], false)
        XCTAssertTrue((bad.response["error"].string ?? "").contains("8 and 22"))
    }

    func testConfigSyncWithOptimisticRetry() async throws {
        let mock = MockHTTP([
            .json(200, #"{"version":1,"config":{"desktop":{"display":{"fontSize":15}},"ios":{"display":{"fontSize":14}}}}"#),
            .json(409, #"{"error":"conflict","version":2,"config":{"desktop":{"display":{"fontSize":18}},"ios":{"display":{"fontSize":14}}}}"#),
            .json(200, #"{"version":3,"config":{"desktop":{"display":{"fontSize":18}},"ios":{"display":{"fontSize":16}}}}"#),
        ])
        let client = SyncClient(hubURL: URL(string: "https://hub.example.com")!, token: "tok", transport: mock.transport)
        let fetched = try await client.fetchConfig()
        XCTAssertEqual(fetched.version, 1)
        XCTAssertEqual(fetched.desktop["display"]["fontSize"].int, 15)

        let updated = try await client.mutateConfig(initial: fetched) { current in
            var map = current.object ?? [:]
            map["ios"] = ["display": ["fontSize": 16]]
            return .object(map)
        }
        XCTAssertEqual(updated.version, 3)
        XCTAssertEqual(updated.desktop["display"]["fontSize"].int, 18)
        XCTAssertEqual(updated.ios["display"]["fontSize"].int, 16)
        XCTAssertEqual(mock.requests.count, 3)
        XCTAssertEqual(mock.requests[0].url?.path, "/v1/config")
    }

    func testPushDeviceRegistrationAndNotify() async throws {
        let mock = MockHTTP([
            .json(200, #"{"ok":true}"#),
            .json(200, #"{"ok":true,"id":"n-1","delivered":1,"failed":0,"apns_configured":true}"#),
            .json(204, ""),
        ])
        let client = SyncClient(hubURL: URL(string: "https://hub.example.com")!, token: "tok", transport: mock.transport)
        let hexToken = String(repeating: "a", count: 64)

        try await client.registerPushDevice(deviceToken: hexToken, environment: "production", label: "Mike's iPhone")
        let res = try await client.sendNotification(
            id: "n-1",
            title: "Build Done",
            body: "All tests passed.",
            target: "phone",
            computer: "hetzner",
            agent: "Crew"
        )
        await client.unregisterPushDevice(deviceToken: hexToken)

        XCTAssertTrue(res.ok)
        XCTAssertEqual(res.id, "n-1")
        XCTAssertEqual(res.delivered, 1)
        XCTAssertEqual(res.apnsConfigured, true)

        XCTAssertEqual(mock.requests.count, 3)
        XCTAssertEqual(mock.requests[0].httpMethod, "PUT")
        XCTAssertEqual(mock.requests[0].url?.path, "/v1/push/devices")
        XCTAssertEqual(mock.requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer tok")
        XCTAssertEqual(mock.requests[1].httpMethod, "POST")
        XCTAssertEqual(mock.requests[1].url?.path, "/v1/notify")
        XCTAssertEqual(mock.requests[2].httpMethod, "DELETE")
        XCTAssertEqual(mock.requests[2].url?.path, "/v1/push/devices")
    }
}

private final class MockHTTP: @unchecked Sendable {
    struct Response: Sendable {
        var status: Int
        var data: Data

        static func json(_ status: Int, _ body: String) -> Response {
            Response(status: status, data: Data(body.utf8))
        }
    }

    private let lock = NSLock()
    private var queue: [Response]
    private var recorded: [URLRequest] = []

    init(_ responses: [Response]) {
        self.queue = responses
    }

    var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    var transport: SyncClient.HTTPTransport {
        { [self] request in try await self.send(request) }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let next: Response = try lock.withLock {
            recorded.append(request)
            guard !queue.isEmpty else {
                throw SyncError.invalidResponse("MockHTTP had no queued response for \(request.url?.absoluteString ?? "")")
            }
            return queue.removeFirst()
        }

        let url = request.url ?? URL(string: "https://hub.example.com")!
        let response = HTTPURLResponse(url: url, statusCode: next.status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        return (next.data, response)
    }
}
