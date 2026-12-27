@testable import CrewKit
import Foundation
import XCTest

#if os(macOS) || os(Linux)
/// Against a real crewd: $CREWD names its binary (bin/test-ios sets it).
final class CrewdTests: XCTestCase {
    private var folder: URL!
    private var queue: DispatchQueue!
    private var connection: Connection!
    private var environment: [String: String] = [:]

    /// Stands in for Claude Code: says hello, then echoes each line typed.
    static let fakeClaude = #"printf 'hello from the fake agent\n'; while IFS= read -r line; do printf 'got: %s\n' "$line"; done"#

    override func setUpWithError() throws {
        guard let crewd = ProcessInfo.processInfo.environment["CREWD"], !crewd.isEmpty else {
            throw XCTSkip("Set CREWD to a crewd binary to test against it.")
        }
        signal(SIGPIPE, SIG_IGN)
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("crewkit-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("project"), withIntermediateDirectories: true)
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = folder.path
        environment["CREW_SOCKET"] = folder.appendingPathComponent("crewd.sock").path
        environment["CREW_STATE"] = folder.appendingPathComponent("state").path
        environment["CREW_SCOPE"] = "0"
        environment["CREW_PROGRAM_CLAUDE"] = CrewdTests.fakeClaude
        queue = DispatchQueue(label: "crewkit-test")
        self.environment = environment
        connection = Connection(queue: queue) { ProcessTransport(executable: crewd, environment: environment) }
    }

    override func tearDown() {
        if let connection, let queue {
            queue.sync {
                connection.shutdown()
            }
            Thread.sleep(forTimeInterval: 0.3)
            queue.sync { connection.disconnect() }
        }
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    private func on<T>(_ body: () -> T) -> T { queue.sync(execute: body) }

    private func wait(_ what: String, timeout: TimeInterval = 10, until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if on(condition) { return }
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTFail("Timed out waiting for \(what)")
    }

    private func create(_ directory: String) -> Result<String, CreateProblem>? {
        var result: Result<String, CreateProblem>?
        on { connection.create(agent: "claude", directory: directory) { result = $0 } }
        wait("create's reply") { result != nil }
        return result
    }

    func testTalksToAnAgentThroughCrewd() throws {
        on { connection.connect() }
        wait("the welcome") { connection.isConnected }
        XCTAssertEqual(on { connection.welcome?.version }, protocolVersion)
        XCTAssertEqual(on { connection.welcome?.home }, folder.path)

        guard case .success(let id)? = create("~/project") else { return XCTFail("create failed") }
        wait("the new agent in the list") { connection.agent(id) != nil }
        XCTAssertEqual(on { connection.agent(id)?.name }, "project")
        XCTAssertEqual(on { connection.displayPath(connection.agent(id)!.directory) }, "~/project")
        XCTAssertEqual(on { connection.recent.first.map(connection.displayPath) }, "~/project")

        on { connection.attach(id, rows: 12, columns: 50) }
        wait("the agent's greeting") { connection.screens[id]?.text.contains("hello from the fake agent") == true }
        XCTAssertEqual(on { connection.screens[id]?.columns }, 50)
        wait("it to run") { connection.agent(id)?.running == true }

        on { connection.say(id, "approve it") }
        wait("its answer") { connection.screens[id]?.text.contains("got: approve it") == true }

        on {
            connection.character(id, "y")
            connection.key(id, .enter)
        }
        wait("a typed y") { connection.screens[id]?.text.contains("got: y") == true }

        // Resizing reflows it.
        on { connection.attach(id, rows: 8, columns: 30) }
        wait("the new size") { connection.screens[id]?.columns == 30 && connection.screens[id]?.rows == 8 }

        on { connection.rename(id, to: "Renamed") }
        wait("the new name") { connection.agent(id)?.name == "Renamed" }

        on { connection.close(id) }
        wait("it to go") { connection.agent(id) == nil && connection.screens[id] == nil }
    }

    func testKeepsTheSupervisorsStream() throws {
        // This crewd as the primary: what the phone posts comes back to it,
        // reaches every other client, and is all there for a new one.
        var stream = SupervisorStream()
        on {
            connection.onStream = { entries, reset, seen in stream.arrived(entries, reset: reset, seen: seen) }
            connection.connect()
        }
        wait("the welcome and the stream") { connection.isConnected }
        XCTAssertEqual(on { connection.welcome?.supportsStream }, true)
        on {
            if let posted = stream.post(["kind": "you", "text": "from the phone"], device: "phone") {
                connection.postToStream([posted])
            }
        }
        wait("the post to come back") { stream.outbox.isEmpty && stream.entries.count == 1 }

        var other = SupervisorStream()
        let crewd = ProcessInfo.processInfo.environment["CREWD"]!
        let environment = self.environment
        let second = Connection(queue: queue) { ProcessTransport(executable: crewd, environment: environment) }
        on {
            second.onStream = { entries, reset, seen in other.arrived(entries, reset: reset, seen: seen) }
            second.connect()
        }
        wait("the stream on another client") { other.entries.first?["text"] == "from the phone" }
        on { connection.clearStream() }
        wait("it cleared everywhere") { other.entries.isEmpty && stream.entries.isEmpty }
        on { second.disconnect() }
    }

    func testCatchesUpAfterReconnecting() throws {
        on { connection.connect() }
        wait("the welcome") { connection.isConnected }
        guard case .success(let id)? = create("~/project") else { return XCTFail("create failed") }
        on {
            connection.attach(id, rows: 10, columns: 40)
            connection.view(id)
        }
        wait("the greeting") { connection.screens[id]?.text.contains("hello from the fake agent") == true }

        // The relay goes away; the agent keeps running in the daemon.
        on { connection.connect() }
        wait("the welcome again") { connection.isConnected }
        on { connection.say(id, "still here") }
        wait("the answer, after reconnecting") { connection.screens[id]?.text.contains("got: still here") == true }
    }

    func testSaysWhyCreateFailed() throws {
        on { connection.connect() }
        wait("the welcome") { connection.isConnected }
        guard case .failure(let problem)? = create("~/nowhere") else { return XCTFail("create succeeded") }
        XCTAssertEqual(problem.code, "missing")

        var completions: [String]?
        on { connection.complete("~/pro") { completions = $0 } }
        wait("completions") { completions != nil }
        XCTAssertEqual(completions, ["~/project/"])
    }

    func testAttentionWhenNobodyViews() throws {
        on { connection.connect() }
        wait("the welcome") { connection.isConnected }
        guard case .success(let id)? = create("~/project") else { return XCTFail("create failed") }
        on { connection.attach(id, rows: 10, columns: 40) }
        // It writes its greeting, goes quiet, and nobody views it.
        wait("attention", timeout: 15) { connection.agent(id)?.attention == true }
        XCTAssertEqual(on { connection.agent(id)?.status }, .attention)
        on { connection.view(id) }
        wait("attention cleared") { connection.agent(id)?.attention == false }
    }

    func testReportsAMissingCrewd() throws {
        let missing = Connection(queue: queue) {
            ProcessTransport(executable: "/bin/sh", arguments: ["-c", "exec crewd-that-isnt-there --stdio"])
        }
        on { missing.connect() }
        wait("it to fail") {
            if case .failed = missing.state { return true }
            return false
        }
        guard case .failed(let reason) = on({ missing.state }) else { return }
        XCTAssertTrue(crewdIsMissing(reason ?? ""), reason ?? "no reason")
    }

    func testPeeksScrollbackWithoutAttaching() throws {
        on { connection.connect() }
        wait("the welcome") { connection.isConnected }
        XCTAssertEqual(on { connection.welcome?.supportsPeek }, true)

        guard case .success(let id)? = create("~/project") else { return XCTFail("create failed") }
        wait("the new agent in the list") { connection.agent(id) != nil }

        // Peeking an unstarted agent returns empty without starting it.
        var unstarted: [String]?
        on { connection.peek(id, lines: 20) { unstarted = $0 } }
        wait("unstarted peek") { unstarted != nil }
        XCTAssertEqual(unstarted, [])
        XCTAssertEqual(on { connection.agent(id)?.started }, false)

        // Attach to a short 5-row terminal and produce >10 lines so earlier ones scroll into scrollback.
        on { connection.attach(id, rows: 5, columns: 50) }
        wait("the greeting") { connection.screens[id]?.text.contains("hello from the fake agent") == true }
        for n in 1...12 {
            on { connection.say(id, "row-\(n)") }
        }
        wait("the last echoed row") { connection.screens[id]?.text.contains("got: row-12") == true }

        // Detach so there is no attached screen, then peek scrollback + visible rows.
        on { connection.detach(id) }
        var peeked: [String]?
        on { connection.peek(id, lines: 40) { peeked = $0 } }
        wait("peeked screen") { peeked != nil }
        XCTAssertTrue(peeked?.contains("hello from the fake agent") == true, "scrollback missing: \(peeked ?? [])")
        XCTAssertTrue(peeked?.contains("got: row-12") == true, "visible tail missing: \(peeked ?? [])")

        var smallTail: [String]?
        on { connection.peek(id, lines: 3) { smallTail = $0 } }
        wait("small peek") { smallTail != nil }
        XCTAssertEqual(smallTail?.count, 3)
        XCTAssertEqual(smallTail?.last, "got: row-12")
    }

    func testRelaysCrewdConfigCliToConnectedClient() throws {
        var desktopCfg = CrewConfig.defaults(for: "desktop")
        var iosCfg = CrewConfig.defaults(for: "ios")
        on {
            connection.onConfigRequest = { req in
                let outcome = CrewConfig.handleRequest(
                    action: req["action"].string ?? "",
                    target: req["target"].string ?? "",
                    key: req["key"].string ?? "",
                    value: req["value"],
                    desktop: desktopCfg,
                    ios: iosCfg
                )
                if let d = outcome.updatedDesktop { desktopCfg = d }
                if let i = outcome.updatedIos { iosCfg = i }
                return outcome.response
            }
            connection.connect()
        }
        wait("the welcome") { connection.isConnected }

        // Run `crewd --config set ios display.fontSize 18` against the live daemon;
        // crewd relays it to `connection.onConfigRequest` and returns the updated JSON!
        let crewd = ProcessInfo.processInfo.environment["CREWD"]!
        let process = Process()
        process.executableURL = URL(fileURLWithPath: crewd)
        process.arguments = [
            "--config",
            "--socket", folder.appendingPathComponent("crewd.sock").path,
            "--state", folder.appendingPathComponent("state").path,
            "set", "ios", "display.fontSize", "18",
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let out = try JSON.parse(data)
        XCTAssertEqual(out["display"]["fontSize"].int, 18)
        XCTAssertEqual(on { iosCfg["display"]["fontSize"].int }, 18)
    }

    func testRelaysFleetAgentsAndEventsToConnectedClient() throws {
        var watchStates: [Bool] = []
        let remoteAgent: JSON = [
            "id": "remote-1",
            "host": "hetzner",
            "computer": "hetzner",
            "name": "API Worker",
            "agent": "claude",
            "folder": "~/api",
            "state": "working",
            "phase": "working",
            "activity": "working",
            "running": true,
            "busy": true,
            "attention": false,
            "failed": false,
            "reachable": true,
            "focused": false,
        ]
        on {
            connection.onFleetRequest = {
                ["scope": "fleet", "agents": [remoteAgent]]
            }
            connection.onFleetWatch = { [weak self] active in
                watchStates.append(active)
                if active {
                    self?.connection.sendFleetSnapshot([remoteAgent])
                }
            }
            connection.connect()
        }
        wait("the welcome") { connection.isConnected }
        XCTAssertEqual(on { connection.welcome?.supportsEvents }, true)

        let crewd = ProcessInfo.processInfo.environment["CREWD"]!
        let sockPath = folder.appendingPathComponent("crewd.sock").path

        // 1. `crewd --agents` relays through `connection.onFleetRequest`.
        let listProc = Process()
        listProc.executableURL = URL(fileURLWithPath: crewd)
        listProc.arguments = ["--agents", "--socket", sockPath]
        let listPipe = Pipe()
        listProc.standardOutput = listPipe
        try listProc.run()
        listProc.waitUntilExit()
        XCTAssertEqual(listProc.terminationStatus, 0)
        let listJson = try JSON.parse(listPipe.fileHandleForReading.readDataToEndOfFile())
        XCTAssertEqual(listJson["scope"].string, "fleet")
        XCTAssertEqual(listJson["agents"].array.count, 1)
        XCTAssertEqual(listJson["agents"][0]["name"].string, "API Worker")

        // 2. `crewd --events --once --state blocked` activates `fleet_watch`, receives pushed event, and turns watch off.
        let subProc = Process()
        subProc.executableURL = URL(fileURLWithPath: crewd)
        subProc.arguments = ["--events", "--socket", sockPath, "--once", "--state", "blocked"]
        let subPipe = Pipe()
        subProc.standardOutput = subPipe
        try subProc.run()

        wait("fleet_watch active") { connection.isFleetWatchActive }
        on {
            let blocked: JSON = [
                "id": "remote-1",
                "host": "hetzner",
                "computer": "hetzner",
                "name": "API Worker",
                "agent": "claude",
                "folder": "~/api",
                "state": "needs you",
                "phase": "blocked",
                "activity": "blocked",
                "kind": "permission",
                "question": "Approve Bash: deploy.sh",
                "running": true,
                "busy": false,
                "attention": true,
                "failed": false,
                "reachable": true,
                "focused": false,
            ]
            connection.sendFleetEvent(event: "state", agent: blocked, prevState: "working", prevPhase: "working")
        }
        subProc.waitUntilExit()
        XCTAssertEqual(subProc.terminationStatus, 0)
        let eventLine = String(data: subPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let ev = try JSON.parse(Data(eventLine.utf8))
        XCTAssertEqual(ev["event"].string, "state")
        XCTAssertEqual(ev["scope"].string, "fleet")
        XCTAssertEqual(ev["name"].string, "API Worker")
        XCTAssertEqual(ev["state"].string, "needs you")
        XCTAssertEqual(ev["prev_state"].string, "working")
        XCTAssertEqual(ev["question"].string, "Approve Bash: deploy.sh")

        wait("fleet_watch deactivated") { !connection.isFleetWatchActive }
        XCTAssertEqual(on { watchStates }, [true, false])
    }

    func testRelaysFleetActionsAndApprovalsViaMcp() throws {
        var streamEntries: [JSON] = []
        var confirmedActions: [String] = []
        on {
            connection.onStream = { entries, reset, _ in
                if reset { streamEntries = entries } else { streamEntries.append(contentsOf: entries) }
            }
            connection.onFleetActionRequest = { req, reply in
                let action = req["action"].string ?? ""
                let confirmed = req["confirmed"].bool ?? false
                if action == "close" && !confirmed {
                    reply([
                        "ok": true,
                        "needsApproval": true,
                        "reason": "running",
                        "summary": "Close running agent API on hetzner",
                        "target": ["host": "hetzner-id", "computer": "hetzner", "session": "api-1", "agent": "API"],
                    ])
                } else {
                    confirmedActions.append("\(action):\(req["agent"].string ?? "")")
                    reply(["ok": true, "id": .string(req["agent"].string ?? ""), "name": "API"])
                }
            }
            connection.connect()
        }
        wait("the welcome") { connection.isConnected }
        XCTAssertEqual(on { connection.welcome?.supportsActions }, true)

        let crewd = ProcessInfo.processInfo.environment["CREWD"]!
        let sockPath = folder.appendingPathComponent("crewd.sock").path

        let mcp = Process()
        mcp.executableURL = URL(fileURLWithPath: crewd)
        mcp.arguments = ["--mcp", "--socket", sockPath]
        let inPipe = Pipe()
        let outPipe = Pipe()
        mcp.standardInput = inPipe
        mcp.standardOutput = outPipe
        try mcp.run()
        defer {
            inPipe.fileHandleForWriting.closeFile()
            mcp.terminate()
            mcp.waitUntilExit()
        }

        let closeCall: JSON = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": ["name": "close_agent", "arguments": ["agent": "API", "computer": "hetzner"]],
        ]
        let line = try JSONEncoder().encode(closeCall) + Data("\n".utf8)
        inPipe.fileHandleForWriting.write(line)
        inPipe.fileHandleForWriting.closeFile()
        mcp.waitUntilExit()
        XCTAssertEqual(mcp.terminationStatus, 0)

        let respText = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resp = try JSON.parse(Data(respText.utf8))
        let payloadText = resp["result"]["content"][0]["text"].string ?? ""
        let payload = try JSON.parse(Data(payloadText.utf8))
        XCTAssertEqual(payload["ok"].bool, true)
        XCTAssertEqual(payload["status"].string, "approval")
        let actionId = payload["id"].string ?? ""
        let actionKey = payload["key"].string ?? ""
        XCTAssertFalse(actionId.isEmpty)

        // Decision card arrived on the shared stream.
        wait("action decision card") {
            streamEntries.contains { $0["key"].string == actionKey && $0["state"].string == "open" }
        }
        XCTAssertTrue(on { confirmedActions.isEmpty })

        // Approving from the client relays confirmed=true and resolves the stream entry.
        on { connection.approveAction(actionId, ok: true) }
        wait("action approved") {
            streamEntries.contains { $0["key"].string == actionKey && $0["state"].string == "approved" }
        }
        XCTAssertEqual(on { confirmedActions }, ["close:api-1"])
    }

    func testSupervisorConfigAndStatusRoundTrip() throws {
        // Config validation for supervisor.agent & supervisor.model.
        let base = CrewConfig.defaults(for: "ios")
        XCTAssertEqual(CrewConfig.getKey(base, key: "supervisor.agent")?.string, "claude")
        XCTAssertEqual(CrewConfig.getKey(base, key: "supervisor.model")?.string, "")
        switch CrewConfig.setKey(target: "ios", doc: base, key: "supervisor.agent", value: .string("codex")) {
        case .success(let updated):
            XCTAssertEqual(CrewConfig.getKey(updated, key: "supervisor.agent")?.string, "codex")
        case .failure(let err):
            XCTFail("Expected codex to validate: \(err.message)")
        }
        switch CrewConfig.setKey(target: "ios", doc: base, key: "supervisor.agent", value: .string("invalid")) {
        case .success:
            XCTFail("Expected invalid supervisor.agent to fail validation")
        case .failure:
            break
        }

        // Live crewd welcome.supervisor + supervisor_config -> supervisor_status round-trip.
        var lastStatus: JSON?
        on {
            connection.onSupervisorStatus = { status in lastStatus = status }
            connection.connect()
        }
        wait("the welcome") { connection.isConnected }
        XCTAssertEqual(on { connection.welcome?.supportsSupervisor }, true)

        on { connection.configureSupervisor(primary: true, agent: "codex", model: "gpt-5") }
        wait("supervisor status updated") {
            lastStatus?["active"].bool == true
                && lastStatus?["agent"].string == "codex"
                && lastStatus?["model"].string == "gpt-5"
                && lastStatus?["state"].string == "idle"
        }
    }

    func testNotifyCliBroadcastRateLimitAndMcpTool() throws {
        var received: [CrewNotification] = []
        on {
            connection.onNotification = { notif in received.append(notif) }
            connection.connect()
        }
        wait("the welcome") { connection.isConnected }
        XCTAssertEqual(on { connection.welcome?.supportsNotify }, true)

        guard case .success(let agentId)? = create("~/project") else { return XCTFail("create failed") }
        wait("the new agent in the list") { connection.agent(agentId) != nil }

        let crewdPath = ProcessInfo.processInfo.environment["CREWD"]!
        let runNotify: ([String], String?) -> (Int32, String, String) = { args, sessionId in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: crewdPath)
            var env = self.environment
            if let sessionId { env["CREW_SESSION"] = sessionId }
            proc.environment = env
            proc.arguments = ["--notify"] + args
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            try! proc.run()
            proc.waitUntilExit()
            let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return (proc.terminationStatus, out, err)
        }

        // 1. Agent notification via `crewd --notify` broadcasts to connected clients.
        let (code1, out1, err1) = runNotify(["--target", "phone", "--title", "Build Done", "All tests passed."], agentId)
        XCTAssertEqual(code1, 0, "stderr: \(err1)")
        XCTAssertTrue(out1.contains("target: phone"))
        wait("first notification") { received.count == 1 }
        let first = on { received[0] }
        XCTAssertEqual(first.title, "Build Done")
        XCTAssertEqual(first.body, "All tests passed.")
        XCTAssertEqual(first.target, "phone")
        XCTAssertEqual(first.fromId, agentId)
        XCTAssertEqual(first.from, "project")
        XCTAssertFalse(first.id.isEmpty)

        // 2. Per-sender rate limit blocks the 5th notification within 5 minutes.
        for i in 2...4 {
            let (code, _, err) = runNotify(["Alert #\(i)"], agentId)
            XCTAssertEqual(code, 0, "attempt \(i) stderr: \(err)")
        }
        wait("four notifications") { received.count == 4 }
        let (code5, _, err5) = runNotify(["Alert #5"], agentId)
        XCTAssertNotEqual(code5, 0)
        XCTAssertTrue(err5.lowercased().contains("rate limit"))

        // 3. Supervisor MCP `notify_user` tool lists and sends a notification.
        let mcp = Process()
        mcp.executableURL = URL(fileURLWithPath: crewdPath)
        mcp.environment = environment
        mcp.arguments = ["--mcp", "--socket", environment["CREW_SOCKET"]!]
        let inPipe = Pipe()
        let outPipe = Pipe()
        mcp.standardInput = inPipe
        mcp.standardOutput = outPipe
        try mcp.run()

        let listReq: JSON = ["jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": [:]]
        let callReq: JSON = [
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": ["name": "notify_user", "arguments": ["message": "Deploy completed.", "target": "desktop"]],
        ]
        inPipe.fileHandleForWriting.write(try JSONEncoder().encode(listReq) + Data("\n".utf8))
        inPipe.fileHandleForWriting.write(try JSONEncoder().encode(callReq) + Data("\n".utf8))
        inPipe.fileHandleForWriting.closeFile()
        mcp.waitUntilExit()
        XCTAssertEqual(mcp.terminationStatus, 0)

        let lines = (String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
            .split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 2)
        let listResp = try JSON.parse(Data(lines[0].utf8))
        let toolNames = listResp["result"]["tools"].array.compactMap { $0["name"].string }
        XCTAssertTrue(toolNames.contains("notify_user"))

        let callResp = try JSON.parse(Data(lines[1].utf8))
        let payload = try JSON.parse(Data((callResp["result"]["content"][0]["text"].string ?? "").utf8))
        XCTAssertEqual(payload["ok"].bool, true)
        XCTAssertEqual(payload["target"].string, "desktop")

        wait("supervisor notification") { received.count == 5 }
        let supNotif = on { received[4] }
        XCTAssertEqual(supNotif.title, "Crew Supervisor")
        XCTAssertEqual(supNotif.body, "Deploy completed.")
        XCTAssertEqual(supNotif.target, "desktop")
        XCTAssertEqual(supNotif.from, "Supervisor")
        XCTAssertEqual(supNotif.fromId, "supervisor")
    }

    func testRelayPrefersResponsiveClientFailsOverAndFallsBackLocally() throws {
        let crewdPath = ProcessInfo.processInfo.environment["CREWD"]!
        let sockPath = environment["CREW_SOCKET"]!

        // Client 1 connects first (simulating an older desktop connection) and ignores relay requests.
        var client1Hits = 0
        var client1ShouldAnswer = false
        on {
            connection.onAgentSendRequest = { _, reply in
                client1Hits += 1
                if client1ShouldAnswer {
                    reply(["ok": true, "status": "queued", "to": ["name": "project", "computer": "client1"]])
                }
            }
            connection.connect()
        }
        wait("client 1 welcome") { connection.isConnected }

        guard case .success(let agentId)? = create("~/project") else { return XCTFail("create failed") }
        wait("agent in list") { connection.agent(agentId) != nil }

        // Client 2 connects later (simulating a live iPhone) and answers immediately.
        let queue2 = DispatchQueue(label: "crewkit-test-client2")
        let connection2 = Connection(queue: queue2) {
            ProcessTransport(executable: crewdPath, environment: self.environment)
        }
        defer { queue2.sync { connection2.disconnect() } }

        var client2Hits = 0
        var client2ShouldAnswer = true
        queue2.sync {
            connection2.onAgentSendRequest = { _, reply in
                client2Hits += 1
                if client2ShouldAnswer {
                    reply(["ok": true, "status": "queued", "to": ["name": "project", "computer": "client2"]])
                }
            }
            connection2.connect()
        }
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if queue2.sync(execute: { connection2.isConnected }) { break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertTrue(queue2.sync { connection2.isConnected })

        func mcpSend(_ text: String) throws -> JSON {
            let mcp = Process()
            mcp.executableURL = URL(fileURLWithPath: crewdPath)
            mcp.environment = environment
            mcp.arguments = ["--mcp", "--socket", sockPath]
            let inPipe = Pipe()
            let outPipe = Pipe()
            mcp.standardInput = inPipe
            mcp.standardOutput = outPipe
            try mcp.run()
            let callReq: JSON = [
                "jsonrpc": "2.0",
                "id": 1,
                "method": "tools/call",
                "params": ["name": "send_message", "arguments": ["agent": "project", "text": .string(text)]],
            ]
            inPipe.fileHandleForWriting.write(try JSONEncoder().encode(callReq) + Data("\n".utf8))
            inPipe.fileHandleForWriting.closeFile()
            mcp.waitUntilExit()
            XCTAssertEqual(mcp.terminationStatus, 0)
            let line = (String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let resp = try JSON.parse(Data(line.utf8))
            return try JSON.parse(Data((resp["result"]["content"][0]["text"].string ?? "").utf8))
        }

        // 1. Most recently active client (client2) is preferred over older silent client1.
        let r1 = try mcpSend("first task")
        XCTAssertEqual(r1["ok"].bool, true)
        XCTAssertEqual(r1["to"]["computer"].string, "client2")
        XCTAssertEqual(queue2.sync { client2Hits }, 1)
        XCTAssertEqual(on { client1Hits }, 0)

        // 2. When client2 stops answering and client1 responds, crewd fails over in the same call.
        queue2.sync { client2ShouldAnswer = false }
        on { client1ShouldAnswer = true }
        let r2 = try mcpSend("second task")
        XCTAssertEqual(r2["ok"].bool, true)
        XCTAssertEqual(r2["to"]["computer"].string, "client1")
        XCTAssertEqual(queue2.sync { client2Hits }, 2)
        XCTAssertEqual(on { client1Hits }, 1)

        // 3. Client2 is now marked unresponsive, so the next request goes straight to client1 with no retry on client2.
        let r3 = try mcpSend("third task")
        XCTAssertEqual(r3["ok"].bool, true)
        XCTAssertEqual(r3["to"]["computer"].string, "client1")
        XCTAssertEqual(queue2.sync { client2Hits }, 2)
        XCTAssertEqual(on { client1Hits }, 2)

        // 4. When all clients are unresponsive, a local target still delivers via local fallback.
        on { client1ShouldAnswer = false }
        let r4 = try mcpSend("local fallback task")
        XCTAssertEqual(r4["ok"].bool, true)
        XCTAssertEqual(r4["to"]["id"].string, agentId)
    }

    func testSupervisorRunsUnconstrainedToolsAcrossClis() throws {
        guard let crewd = ProcessInfo.processInfo.environment["CREWD"], !crewd.isEmpty else {
            throw XCTSkip("Set CREWD to a crewd binary to test against it.")
        }

        let binDir = folder.appendingPathComponent("fake-bin")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let logDir = folder.appendingPathComponent("logs")
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)

        func writeExe(_ name: String, _ body: String) throws {
            let url = binDir.appendingPathComponent(name)
            try Data(body.utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }

        let claudeLog = logDir.appendingPathComponent("claude.log").path
        try writeExe("claude", """
        #!/bin/sh
        {
          printf 'PWD=%s\\n' "$(pwd)"
          for a in "$@"; do printf 'ARG=%s\\n' "$a"; done
        } > '\(claudeLog)'
        while IFS= read -r line; do
          printf '{"type":"assistant","session_id":"cl-1","message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":"git status"}},{"type":"tool_use","name":"Read","input":{"file_path":"/tmp/supervisor_agent.cpp"}}]}}\\n'
          printf '{"type":"result","session_id":"cl-1","result":"Claude unconstrained ok."}\\n'
        done
        """)

        let codexLog = logDir.appendingPathComponent("codex.log").path
        try writeExe("codex", """
        #!/bin/sh
        {
          printf 'PWD=%s\\n' "$(pwd)"
          for a in "$@"; do printf 'ARG=%s\\n' "$a"; done
        } > '\(codexLog)'
        printf '{"type":"thread.started","thread_id":"cx-1"}\\n'
        printf '{"type":"item.started","item":{"type":"command_execution","command":"ls -la"}}\\n'
        printf '{"type":"item.completed","item":{"type":"agent_message","phase":"final_answer","text":"Codex unconstrained ok."}}\\n'
        printf '{"type":"turn.completed"}\\n'
        """)

        let agyLog = logDir.appendingPathComponent("agy.log").path
        try writeExe("agy", """
        #!/bin/sh
        {
          printf 'PWD=%s\\n' "$(pwd)"
          for a in "$@"; do printf 'ARG=%s\\n' "$a"; done
        } > '\(agyLog)'
        while IFS= read -r line; do
          printf '{"type":"assistant","session_id":"ag-1","message":{"content":[{"type":"tool_use","name":"run_command","input":{"CommandLine":"pwd"}}]}}\\n'
          printf '{"type":"result","session_id":"ag-1","result":"Agy unconstrained ok."}\\n'
        done
        """)

        var supEnv = environment
        supEnv["PATH"] = binDir.path + ":" + (supEnv["PATH"] ?? "/usr/bin:/bin")
        supEnv["CREW_SOCKET"] = folder.appendingPathComponent("sup.sock").path
        supEnv["CREW_STATE"] = folder.appendingPathComponent("sup-state").path
        let supQueue = DispatchQueue(label: "crewkit-sup-test")
        let supConn = Connection(queue: supQueue) { ProcessTransport(executable: crewd, environment: supEnv) }
        defer {
            supQueue.sync { supConn.shutdown() }
            Thread.sleep(forTimeInterval: 0.2)
            supQueue.sync { supConn.disconnect() }
        }

        var entries: [JSON] = []
        var lastStatus: JSON?
        supQueue.sync {
            supConn.onStream = { batch, reset, _ in
                if reset { entries = batch } else { entries.append(contentsOf: batch) }
            }
            supConn.onSupervisorStatus = { st in lastStatus = st }
            supConn.connect()
        }

        func waitSup(_ what: String, until cond: () -> Bool) {
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                if supQueue.sync(execute: cond) { return }
                Thread.sleep(forTimeInterval: 0.02)
            }
            XCTFail("Timed out waiting for \(what)")
        }

        waitSup("welcome") { supConn.isConnected }

        // 1. Claude: unconstrained built-in tools + user MCPs + HOME cwd + native tool summaries.
        supQueue.sync { supConn.configureSupervisor(primary: true, agent: "claude", model: "") }
        waitSup("claude idle") { lastStatus?["active"].bool == true && lastStatus?["agent"].string == "claude" }
        supQueue.sync {
            supConn.postToStream([["key": "u/cl1", "kind": "you", "text": "check git", "at": 1]])
        }
        waitSup("claude reply") {
            entries.contains { $0["key"].string == "r/u/cl1" && $0["status"].string == "done" }
        }
        let claudeLines = try String(contentsOfFile: claudeLog, encoding: .utf8).components(separatedBy: .newlines)
        XCTAssertTrue(claudeLines.contains("PWD=\(folder.path)"), "Expected HOME cwd, got \(claudeLines)")
        XCTAssertTrue(claudeLines.contains("ARG=--mcp-config"))
        XCTAssertTrue(claudeLines.contains("ARG=--permission-mode"))
        XCTAssertTrue(claudeLines.contains("ARG=bypassPermissions"))
        XCTAssertTrue(claudeLines.contains("ARG=--allow-dangerously-skip-permissions"))
        XCTAssertTrue(claudeLines.contains("ARG=--append-system-prompt"))
        XCTAssertFalse(claudeLines.contains("ARG=--tools"))
        XCTAssertFalse(claudeLines.contains("ARG=--strict-mcp-config"))
        XCTAssertFalse(claudeLines.contains("ARG=--effort"))
        XCTAssertFalse(claudeLines.contains("ARG=--system-prompt"))
        let claudeActions = supQueue.sync {
            entries.filter { $0["kind"].string == "action" && $0["replyTo"].string == "u/cl1" }
                .compactMap { $0["text"].string }
        }
        XCTAssertEqual(claudeActions, ["Ran git status", "Read supervisor_agent.cpp"])

        // 2. Codex: bypasses sandbox/approvals instead of read-only sandbox + native command summaries.
        supQueue.sync { supConn.configureSupervisor(primary: true, agent: "codex", model: "") }
        waitSup("codex idle") { lastStatus?["agent"].string == "codex" && lastStatus?["state"].string == "idle" }
        supQueue.sync {
            supConn.postToStream([["key": "u/cx1", "kind": "you", "text": "list dir", "at": 2]])
        }
        waitSup("codex reply") {
            entries.contains { $0["key"].string == "r/u/cx1" && $0["status"].string == "done" }
        }
        let codexLines = try String(contentsOfFile: codexLog, encoding: .utf8).components(separatedBy: .newlines)
        XCTAssertTrue(codexLines.contains("PWD=\(folder.path)"))
        XCTAssertTrue(codexLines.contains("ARG=--dangerously-bypass-approvals-and-sandbox"))
        XCTAssertFalse(codexLines.contains("ARG=--sandbox"))
        XCTAssertFalse(codexLines.contains("ARG=read-only"))
        XCTAssertFalse(codexLines.contains { $0.contains("model_reasoning_effort") })
        let codexActions = supQueue.sync {
            entries.filter { $0["kind"].string == "action" && $0["replyTo"].string == "u/cx1" }
                .compactMap { $0["text"].string }
        }
        XCTAssertEqual(codexActions, ["Ran ls -la"])

        // 3. Agy: keeps --dangerously-skip-permissions and drops --disable-slash-commands.
        supQueue.sync { supConn.configureSupervisor(primary: true, agent: "agy", model: "") }
        waitSup("agy idle") { lastStatus?["agent"].string == "agy" && lastStatus?["state"].string == "idle" }
        supQueue.sync {
            supConn.postToStream([["key": "u/ag1", "kind": "you", "text": "check pwd", "at": 3]])
        }
        waitSup("agy reply") {
            entries.contains { $0["key"].string == "r/u/ag1" && $0["status"].string == "done" }
        }
        let agyLines = try String(contentsOfFile: agyLog, encoding: .utf8).components(separatedBy: .newlines)
        XCTAssertTrue(agyLines.contains("PWD=\(folder.path)"))
        XCTAssertTrue(agyLines.contains("ARG=--dangerously-skip-permissions"))
        XCTAssertTrue(agyLines.contains("ARG=--settings"))
        XCTAssertFalse(agyLines.contains("ARG=--disable-slash-commands"))
        let agyActions = supQueue.sync {
            entries.filter { $0["kind"].string == "action" && $0["replyTo"].string == "u/ag1" }
                .compactMap { $0["text"].string }
        }
        XCTAssertEqual(agyActions, ["Ran pwd"])
    }

    func testImageUploadForAgentAndSupervisor() throws {
        guard let crewd = ProcessInfo.processInfo.environment["CREWD"], !crewd.isEmpty else {
            throw XCTSkip("Set CREWD to a crewd binary to test against it.")
        }

        // 1. Agent pasteImage saves the bytes on disk and pastes the remote path into the PTY.
        on { connection.connect() }
        wait("welcome") { connection.isConnected }
        XCTAssertEqual(on { connection.welcome?.supportsPasteImage }, true)
        XCTAssertEqual(on { connection.welcome?.supportsUploadImage }, true)

        guard case .success(let agentId)? = create("~/project") else { return XCTFail("create failed") }
        on { connection.attach(agentId, rows: 24, columns: 80) }
        wait("agent greeting") {
            self.connection.screens[agentId]?.text.contains("hello from the fake agent") == true
        }

        let samplePng = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02, 0x03])
        var pastedPath: String?
        var pasteErr: String?
        on {
            connection.pasteImage(agentId, data: samplePng, ext: "png") { path, err in
                pastedPath = path
                pasteErr = err
            }
        }
        wait("pasteImage reply") { pastedPath != nil || pasteErr != nil }
        XCTAssertNil(pasteErr)
        let agentImagePath = try XCTUnwrap(pastedPath)
        defer { try? FileManager.default.removeItem(atPath: agentImagePath) }
        XCTAssertTrue(agentImagePath.hasSuffix(".png"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: agentImagePath)), samplePng)
        on { connection.key(agentId, .enter) }
        wait("agent echoes pasted path") {
            self.connection.screens[agentId]?.text.contains(agentImagePath) == true
        }

        // 2. Session-less uploadImage + Supervisor stream_post delivers native image blocks to Claude
        //    and `-i <path>` to Codex.
        let binDir = folder.appendingPathComponent("img-bin")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let logDir = folder.appendingPathComponent("img-logs")
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)

        func writeExe(_ name: String, _ body: String) throws {
            let url = binDir.appendingPathComponent(name)
            try Data(body.utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }

        let claudeStdinLog = logDir.appendingPathComponent("claude-stdin.jsonl").path
        try writeExe("claude", """
        #!/bin/sh
        while IFS= read -r line; do
          printf '%s\\n' "$line" >> '\(claudeStdinLog)'
          printf '{"type":"result","session_id":"cl-img-1","result":"Saw the screenshot."}\\n'
        done
        """)

        let codexArgsLog = logDir.appendingPathComponent("codex-args.log").path
        try writeExe("codex", """
        #!/bin/sh
        {
          for a in "$@"; do printf '%s\\n' "$a"; done
        } > '\(codexArgsLog)'
        printf '{"type":"thread.started","thread_id":"cx-img-1"}\\n'
        printf '{"type":"item.completed","item":{"type":"agent_message","phase":"final_answer","text":"Codex saw it."}}\\n'
        printf '{"type":"turn.completed"}\\n'
        """)

        var supEnv = environment
        supEnv["PATH"] = binDir.path + ":" + (supEnv["PATH"] ?? "/usr/bin:/bin")
        supEnv["CREW_SOCKET"] = folder.appendingPathComponent("sup-img.sock").path
        supEnv["CREW_STATE"] = folder.appendingPathComponent("sup-img-state").path
        let supQueue = DispatchQueue(label: "crewkit-sup-img-test")
        let supConn = Connection(queue: supQueue) { ProcessTransport(executable: crewd, environment: supEnv) }
        defer {
            supQueue.sync { supConn.shutdown() }
            Thread.sleep(forTimeInterval: 0.2)
            supQueue.sync { supConn.disconnect() }
        }

        var entries: [JSON] = []
        var lastStatus: JSON?
        supQueue.sync {
            supConn.onStream = { batch, reset, _ in
                if reset { entries = batch } else { entries.append(contentsOf: batch) }
            }
            supConn.onSupervisorStatus = { st in lastStatus = st }
            supConn.connect()
        }
        func waitSup(_ what: String, until cond: () -> Bool) {
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                if supQueue.sync(execute: cond) { return }
                Thread.sleep(forTimeInterval: 0.02)
            }
            XCTFail("Timed out waiting for \(what)")
        }
        waitSup("welcome") { supConn.isConnected }

        let sampleJpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0xFF, 0xD9])
        var uploadedPath: String?
        var uploadErr: String?
        supQueue.sync {
            supConn.uploadImage(data: sampleJpeg, ext: "jpg") { path, err in
                uploadedPath = path
                uploadErr = err
            }
        }
        waitSup("uploadImage reply") { uploadedPath != nil || uploadErr != nil }
        XCTAssertNil(uploadErr)
        let supImagePath = try XCTUnwrap(uploadedPath)
        defer { try? FileManager.default.removeItem(atPath: supImagePath) }
        XCTAssertTrue(supImagePath.hasSuffix(".jpg"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: supImagePath)), sampleJpeg)

        // Claude image-only post (empty caption) still triggers Supervisor with inline base64 image block.
        supQueue.sync { supConn.configureSupervisor(primary: true, agent: "claude", model: "") }
        waitSup("claude idle") { lastStatus?["active"].bool == true && lastStatus?["agent"].string == "claude" }
        supQueue.sync {
            supConn.postToStream([[
                "key": "u/img-cl",
                "kind": "you",
                "text": "",
                "images": [["path": .string(supImagePath), "mime": "image/jpeg"]],
                "at": 10,
            ]])
        }
        waitSup("claude image reply") {
            entries.contains { $0["key"].string == "r/u/img-cl" && $0["status"].string == "done" }
        }
        let claudeLine = try String(contentsOfFile: claudeStdinLog, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let claudeMsg = try JSON.parse(Data(claudeLine.utf8))
        let contentBlocks = claudeMsg["message"]["content"].array
        XCTAssertEqual(contentBlocks.count, 2)
        XCTAssertEqual(contentBlocks[0]["type"].string, "image")
        XCTAssertEqual(contentBlocks[0]["source"]["type"].string, "base64")
        XCTAssertEqual(contentBlocks[0]["source"]["media_type"].string, "image/jpeg")
        XCTAssertEqual(contentBlocks[0]["source"]["data"].string, sampleJpeg.base64EncodedString())
        XCTAssertEqual(contentBlocks[1]["type"].string, "text")
        XCTAssertTrue(contentBlocks[1]["text"].string?.contains(supImagePath) == true)

        // Codex receives `-i <path>` in its CLI arguments.
        supQueue.sync { supConn.configureSupervisor(primary: true, agent: "codex", model: "") }
        waitSup("codex idle") { lastStatus?["agent"].string == "codex" && lastStatus?["state"].string == "idle" }
        supQueue.sync {
            supConn.postToStream([[
                "key": "u/img-cx",
                "kind": "you",
                "text": "check this screenshot",
                "images": [["path": .string(supImagePath), "mime": "image/jpeg"]],
                "at": 20,
            ]])
        }
        waitSup("codex image reply") {
            entries.contains { $0["key"].string == "r/u/img-cx" && $0["status"].string == "done" }
        }
        let codexArgs = try String(contentsOfFile: codexArgsLog, encoding: .utf8).components(separatedBy: .newlines)
        let flagIdx = try XCTUnwrap(codexArgs.firstIndex(of: "-i"))
        XCTAssertEqual(codexArgs[flagIdx + 1], supImagePath)
    }

    func testAnswersMultiQuestionAndFreeTextChoice() throws {
        let crewd = try XCTUnwrap(ProcessInfo.processInfo.environment["CREWD"])
        var env = environment
        env["CREW_SOCKET"] = folder.appendingPathComponent("mc.sock").path
        env["CREW_STATE"] = folder.appendingPathComponent("mc-state").path
        env["CREW_PROGRAM_CLAUDE"] = """
        stty raw -echo
        printf '\\033]7501;state=blocked:kind=question\\007Which storage?\\r\\n❯ 1. Postgres\\r\\n  Managed cluster\\r\\n  2. Type something.\\r\\nEnter to select · Esc to cancel'
        k1=$(dd bs=1 count=1 2>/dev/null)
        line=''
        while true; do
          c=$(dd bs=1 count=1 2>/dev/null)
          [ "$c" = "$(printf '\\r')" ] && break
          [ "$c" = "$(printf '\\n')" ] && break
          line="$line$c"
        done
        printf '\\033[2J\\033[HProceed?\\r\\n❯ 1. Yes\\r\\n  2. No\\r\\nEnter to select · Esc to cancel'
        k2=$(dd bs=1 count=1 2>/dev/null)
        printf '\\033[2J\\033[HANSWERED:%s:%s:%s' "$k1" "$line" "$k2"
        sleep 5
        """
        let q = DispatchQueue(label: "crewkit-mc-test")
        let conn = Connection(queue: q) { ProcessTransport(executable: crewd, environment: env) }
        defer {
            q.sync { conn.shutdown() }
            Thread.sleep(forTimeInterval: 0.2)
            q.sync { conn.disconnect() }
        }
        func waitFor(_ what: String, until cond: () -> Bool) {
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                if q.sync(execute: cond) { return }
                Thread.sleep(forTimeInterval: 0.02)
            }
            XCTFail("Timed out waiting for \(what)")
        }

        q.sync { conn.connect() }
        waitFor("welcome") { conn.isConnected }

        var created: Result<String, CreateProblem>?
        q.sync { conn.create(agent: "claude", directory: "~/project") { created = $0 } }
        waitFor("create") { created != nil }
        guard case .success(let id)? = created else { return XCTFail("create failed") }

        q.sync { conn.attach(id, rows: 12, columns: 80) }
        waitFor("question 1") {
            let req = conn.agent(id)?.observation["request"] ?? .null
            return !(req["id"].string ?? "").isEmpty && req["choices"].array.count == 2
        }

        let req1 = q.sync { conn.agent(id)!.observation["request"] }
        let id1 = try XCTUnwrap(req1["id"].string)
        XCTAssertEqual(req1["question"].string, "Which storage?")
        XCTAssertEqual(req1["choices"][0]["description"].string, "Managed cluster")
        XCTAssertEqual(req1["choices"][1]["freeText"].bool, true)

        var ok1: Bool?
        q.sync {
            conn.answer(id, requestID: id1, choice: "2", text: "SQLite local") { ok1 = $0 }
        }
        waitFor("answer 1 reply") { ok1 != nil }
        XCTAssertEqual(ok1, true)

        waitFor("question 2") {
            let req = conn.agent(id)?.observation["request"] ?? .null
            let reqID = req["id"].string ?? ""
            return !reqID.isEmpty && reqID != id1 && req["question"].string == "Proceed?"
        }
        let id2 = try XCTUnwrap(q.sync { conn.agent(id)?.observation["request"]["id"].string })

        var ok2: Bool?
        q.sync {
            conn.answer(id, requestID: id2, choice: "1") { ok2 = $0 }
        }
        waitFor("answer 2 reply") { ok2 != nil }
        XCTAssertEqual(ok2, true)

        waitFor("final output") {
            conn.screens[id]?.text.contains("ANSWERED:2:SQLite local:1") == true
        }
    }

    func testCodexSupervisorWaitsForCleanExitAndRetriesActiveWriter() throws {
        let crewd = try XCTUnwrap(ProcessInfo.processInfo.environment["CREWD"])
        let binDir = folder.appendingPathComponent("codex-race-bin")
        let stateDir = folder.appendingPathComponent("codex-race-state")
        let lockFile = folder.appendingPathComponent("codex-writer.lock").path
        let attemptFile = folder.appendingPathComponent("codex-t2-attempts").path
        let abortedFile = folder.appendingPathComponent("codex-aborted").path
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)

        // Fake `codex` that:
        // 1. Holds a writer lock for 120ms AFTER emitting `final_answer` (simulating turn.completed + app-server release).
        //    If killed by SIGTERM during teardown, records `abortedFile`!
        // 2. On Turn 2's very first attempt, simulates a transient `already has an active writer (code -32600)` error on stderr
        //    even after clean exit, verifying crewd retries on the SAME thread without losing conversation ID or erroring.
        let fakeCodex = binDir.appendingPathComponent("codex")
        let script = """
        #!/bin/sh
        prompt="$CREW_SUPERVISOR_PROMPT"
        if [ -f '\(lockFile)' ]; then
          echo "Error: thread/resume: thread/resume failed: thread cx-race-1 already has an active writer (code -32600)" >&2
          exit 1
        fi
        if [ "$prompt" = "turn two" ]; then
          if [ ! -f '\(attemptFile)' ]; then
            echo 1 > '\(attemptFile)'
            echo "Error: thread/resume: thread/resume failed: thread cx-race-1 already has an active writer (code -32600)" >&2
            exit 1
          fi
          echo "2:$CREW_SUPERVISOR_CONVERSATION" > '\(attemptFile)'
          printf '{"type":"thread.started","thread_id":"cx-race-1"}\\n'
          printf '{"type":"item.completed","item":{"type":"agent_message","phase":"final_answer","text":"Second reply ok."}}\\n'
          printf '{"type":"turn.completed"}\\n'
          exit 0
        fi
        trap 'echo aborted > "\(abortedFile)"; rm -f "\(lockFile)"; exit 143' TERM
        touch '\(lockFile)'
        printf '{"type":"thread.started","thread_id":"cx-race-1"}\\n'
        printf '{"type":"item.completed","item":{"type":"agent_message","phase":"final_answer","text":"First reply ok."}}\\n'
        sleep 0.12
        printf '{"type":"turn.completed"}\\n'
        rm -f '\(lockFile)'
        exit 0
        """
        try Data(script.utf8).write(to: fakeCodex)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCodex.path)

        var env = environment
        env["PATH"] = binDir.path + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        env["CREW_SOCKET"] = folder.appendingPathComponent("codex-race.sock").path
        env["CREW_STATE"] = stateDir.path
        let q = DispatchQueue(label: "crewkit-codex-race-test")
        let conn = Connection(queue: q) { ProcessTransport(executable: crewd, environment: env) }
        defer {
            q.sync { conn.shutdown() }
            Thread.sleep(forTimeInterval: 0.2)
            q.sync { conn.disconnect() }
        }
        var entries: [JSON] = []
        var lastStatus: JSON?
        q.sync {
            conn.onStream = { batch, reset, _ in
                if reset { entries = batch } else { entries.append(contentsOf: batch) }
            }
            conn.onSupervisorStatus = { st in lastStatus = st }
            conn.connect()
        }
        func waitFor(_ what: String, timeout: TimeInterval = 10, until cond: () -> Bool) {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if q.sync(execute: cond) { return }
                Thread.sleep(forTimeInterval: 0.02)
            }
            XCTFail("Timed out waiting for \(what)")
        }

        waitFor("welcome") { conn.isConnected }
        q.sync { conn.configureSupervisor(primary: true, agent: "codex", model: "") }
        waitFor("codex idle") { lastStatus?["active"].bool == true && lastStatus?["agent"].string == "codex" }

        // Post two turns back-to-back so turn two is queued while turn one is running.
        q.sync {
            conn.postToStream([
                ["key": "u/race-1", "kind": "you", "text": "turn one", "at": 100],
                ["key": "u/race-2", "kind": "you", "text": "turn two", "at": 101],
            ])
        }
        waitFor("both replies done") {
            let r1 = entries.last(where: { $0["key"].string == "r/u/race-1" })
            let r2 = entries.last(where: { $0["key"].string == "r/u/race-2" })
            return r1?["status"].string == "done" && r2?["status"].string == "done"
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: abortedFile),
                       "Turn 1 should finish cleanly without SIGTERM abort")
        let r1 = q.sync { entries.last(where: { $0["key"].string == "r/u/race-1" }) }
        let r2 = q.sync { entries.last(where: { $0["key"].string == "r/u/race-2" }) }
        XCTAssertEqual(r1?["text"].string, "First reply ok.")
        XCTAssertEqual(r2?["text"].string, "Second reply ok.")
        let attemptContent = try String(contentsOfFile: attemptFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(attemptContent, "2:cx-race-1",
                       "Retry should preserve the same Codex conversation/thread ID")
    }

    func testChunkedVideoUploadToAgentAndSupervisor() throws {
        // 1. Chunked video upload to a running agent: streams multiple chunks,
        //    reports progress, writes 0600 .mp4 on disk, and pastes its path.
        on { connection.connect() }
        wait("welcome") { connection.isConnected }
        XCTAssertEqual(on { connection.welcome?.supportsUploadMedia }, true)

        guard case .success(let id)? = create("~/project") else { return XCTFail("create failed") }
        on { connection.attach(id, rows: 12, columns: 120) }
        wait("agent running") { connection.agent(id)?.running == true }

        // Build a deterministic 48 KiB synthetic MP4 payload across 3 x 16 KiB chunks.
        var payload = Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, 0x6D, 0x70, 0x34, 0x32])
        payload.append(Data(repeating: 0xAB, count: 48 * 1024 - payload.count))
        let srcURL = folder.appendingPathComponent("clip.mp4")
        try payload.write(to: srcURL)

        var pastedPath: String?
        var pasteErr: String?
        var progressValues: [Double] = []
        on {
            connection.uploadMedia(
                fileURL: srcURL,
                ext: "mp4",
                pasteToAgent: id,
                chunkSize: 16 * 1024,
                progress: { progressValues.append($0) }
            ) { path, err in
                pastedPath = path
                pasteErr = err
            }
        }
        wait("chunked agent upload reply") { pastedPath != nil || pasteErr != nil }
        XCTAssertNil(pasteErr)
        let remotePath = try XCTUnwrap(pastedPath)
        defer { try? FileManager.default.removeItem(atPath: remotePath) }
        XCTAssertTrue(remotePath.hasSuffix(".mp4"), "expected .mp4 path, got \(remotePath)")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: remotePath)), payload)
        XCTAssertGreaterThanOrEqual(progressValues.count, 3)
        XCTAssertEqual(progressValues.last ?? 0, 1.0, accuracy: 0.001)
        let attrs = try FileManager.default.attributesOfItem(atPath: remotePath)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        on { connection.key(id, .enter) }
        wait("agent received video path") {
            connection.screens[id]?.text.contains("got: \(remotePath)") == true
        }

        // 2. Session-less chunked video upload + Supervisor: Claude receives the
        //    video path in text (never as a broken base64 image block) and Codex
        //    does NOT pass the video to `-i`.
        let crewd = try XCTUnwrap(ProcessInfo.processInfo.environment["CREWD"])
        let supBinDir = folder.appendingPathComponent("sup-vid-bin")
        let supStateDir = folder.appendingPathComponent("sup-vid-state")
        let claudeStdinLog = folder.appendingPathComponent("claude-vid-stdin.log").path
        let codexArgsLog = folder.appendingPathComponent("codex-vid-args.log").path
        try FileManager.default.createDirectory(at: supBinDir, withIntermediateDirectories: true)

        let fakeClaude = supBinDir.appendingPathComponent("claude")
        let claudeScript = """
        #!/bin/sh
        while IFS= read -r line; do
          printf '%s\\n' "$line" >> '\(claudeStdinLog)'
          printf '{"type":"result","session_id":"cl-vid-1","result":"Got the video."}\\n'
        done
        """
        try Data(claudeScript.utf8).write(to: fakeClaude)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeClaude.path)

        let fakeCodex = supBinDir.appendingPathComponent("codex")
        let codexScript = """
        #!/bin/sh
        printf '%s\\n' "$@" > '\(codexArgsLog)'
        printf '{"type":"thread.started","thread_id":"cx-vid-1"}\\n'
        printf '{"type":"item.completed","item":{"type":"agent_message","phase":"final_answer","text":"Codex got the video."}}\\n'
        printf '{"type":"turn.completed"}\\n'
        """
        try Data(codexScript.utf8).write(to: fakeCodex)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCodex.path)

        var supEnv = environment
        supEnv["PATH"] = supBinDir.path + ":" + (supEnv["PATH"] ?? "/usr/bin:/bin")
        supEnv["CREW_SOCKET"] = folder.appendingPathComponent("sup-vid.sock").path
        supEnv["CREW_STATE"] = supStateDir.path

        let supQueue = DispatchQueue(label: "crewkit-sup-vid-test")
        let supConn = Connection(queue: supQueue) { ProcessTransport(executable: crewd, environment: supEnv) }
        defer {
            supQueue.sync { supConn.shutdown() }
            Thread.sleep(forTimeInterval: 0.2)
            supQueue.sync { supConn.disconnect() }
        }
        var entries: [JSON] = []
        var lastStatus: JSON?
        supQueue.sync {
            supConn.onStream = { batch, reset, _ in
                if reset { entries = batch } else { entries.append(contentsOf: batch) }
            }
            supConn.onSupervisorStatus = { lastStatus = $0 }
            supConn.connect()
        }
        func waitSup(_ what: String, until cond: () -> Bool) {
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                if supQueue.sync(execute: cond) { return }
                Thread.sleep(forTimeInterval: 0.02)
            }
            XCTFail("Timed out waiting for \(what)")
        }
        waitSup("sup welcome") { supConn.isConnected }

        var supPath: String?
        var supErr: String?
        supQueue.sync {
            supConn.uploadMedia(data: payload, ext: "mp4", pasteToAgent: nil, chunkSize: 16 * 1024) { path, err in
                supPath = path
                supErr = err
            }
        }
        waitSup("sup uploadMedia reply") { supPath != nil || supErr != nil }
        XCTAssertNil(supErr)
        let supVideoPath = try XCTUnwrap(supPath)
        defer { try? FileManager.default.removeItem(atPath: supVideoPath) }
        XCTAssertTrue(supVideoPath.hasSuffix(".mp4"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: supVideoPath)), payload)

        // Claude Supervisor: plain text content mentioning "Attached video:", NO base64 image block.
        supQueue.sync { supConn.configureSupervisor(primary: true, agent: "claude", model: "") }
        waitSup("claude idle") { lastStatus?["active"].bool == true && lastStatus?["agent"].string == "claude" }
        supQueue.sync {
            supConn.postToStream([[
                "key": "u/vid-cl",
                "kind": "you",
                "text": "",
                "images": [["path": .string(supVideoPath), "mime": "video/mp4"]],
                "at": 10,
            ]])
        }
        waitSup("claude video reply") {
            entries.contains { $0["key"].string == "r/u/vid-cl" && $0["status"].string == "done" }
        }
        let claudeLine = try String(contentsOfFile: claudeStdinLog, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let claudeMsg = try JSON.parse(Data(claudeLine.utf8))
        let contentStr = try XCTUnwrap(claudeMsg["message"]["content"].string,
                                       "Video-only Claude turn should send text string, not base64 image blocks")
        XCTAssertTrue(contentStr.contains("Attached video: \(supVideoPath)"))

        // Codex Supervisor: does NOT pass `-i` for videos, includes path in prompt.
        supQueue.sync { supConn.configureSupervisor(primary: true, agent: "codex", model: "") }
        waitSup("codex idle") { lastStatus?["agent"].string == "codex" && lastStatus?["state"].string == "idle" }
        supQueue.sync {
            supConn.postToStream([[
                "key": "u/vid-cx",
                "kind": "you",
                "text": "check this clip",
                "images": [["path": .string(supVideoPath), "mime": "video/mp4"]],
                "at": 20,
            ]])
        }
        waitSup("codex video reply") {
            entries.contains { $0["key"].string == "r/u/vid-cx" && $0["status"].string == "done" }
        }
        let codexArgs = try String(contentsOfFile: codexArgsLog, encoding: .utf8).components(separatedBy: .newlines)
        XCTAssertFalse(codexArgs.contains("-i"), "Codex must not receive -i for video attachments")
        XCTAssertTrue(codexArgs.contains(where: { $0.contains("Attached video: \(supVideoPath)") }))
    }
}
#endif
