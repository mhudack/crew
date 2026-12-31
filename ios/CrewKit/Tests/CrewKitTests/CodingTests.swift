@testable import CrewKit
import XCTest

final class CodingTests: XCTestCase {
    func testCBORRoundTrips() throws {
        let value: CBOR = [
            "t": "update", "id": "abc", "n": -1, "big": .int(1 << 40), "neg": .int(-500), "yes": true, "no": false,
            "none": nil, "bytes": .bytes([0, 1, 255]), "list": [1, "two", [3]], "pi": 3.5, "é": "ünïcødé 🚀",
        ]
        XCTAssertEqual(try CBOR.decode(value.encoded()), value)
    }

    func testCBORReadsWhatOthersWrite() throws {
        // Indefinite-length text, array and map; a half float; a tag.
        let bytes: [UInt8] = [0xbf, 0x61, 0x61, 0x9f, 0x01, 0xf9, 0x3c, 0x00, 0xff, 0x61, 0x62, 0x7f, 0x62, 0x68, 0x69, 0xff,
                              0x61, 0x63, 0xc1, 0x18, 0x64, 0xff]
        let value = try CBOR.decode(bytes)
        XCTAssertEqual(value["a"], [1, 1.0])
        XCTAssertEqual(value["b"], "hi")
        XCTAssertEqual(value["c"], 100)
    }

    func testCBORRefusesGarbage() {
        XCTAssertThrowsError(try CBOR.decode([0x9f, 0x01]))
        XCTAssertThrowsError(try CBOR.decode([0x62, 0xff, 0xfe]))
        XCTAssertThrowsError(try CBOR.decode([0x01, 0x02]))
        XCTAssertThrowsError(try CBOR.decode([0x5b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff]))
    }

    func testFramesSplitAnywhere() throws {
        let messages: [CBOR] = [["t": "a"], ["t": "b", "list": [1, 2, 3]], ["t": "c"]]
        let bytes = messages.flatMap(Frame.encode)
        for split in 0...bytes.count {
            var decoder = FrameDecoder()
            let got = try decoder.push(Array(bytes[..<split])) + decoder.push(Array(bytes[split...]))
            XCTAssertEqual(got, messages)
        }
        var decoder = FrameDecoder()
        var got: [CBOR] = []
        for byte in bytes { got += try decoder.push([byte]) }
        XCTAssertEqual(got, messages)
    }

    func testFramesRefuseWhatIsntCrewd() {
        var decoder = FrameDecoder()
        XCTAssertThrowsError(try decoder.push([0x7f, 0xff, 0xff, 0xff]))
        var other = FrameDecoder()
        XCTAssertThrowsError(try other.push(Frame.encode([1, 2])))
    }

    func testRowsDecode() {
        let fg: Int64 = 0x01 << 24 | 2, bg: Int64 = 0x04 << 24
        let rgb: Int64 = 0x12_34_56
        let row: CBOR = [
            [1, .int(fg), .int(bg), 1, "ab c"],
            [0, .int(0x02 << 24), .int(rgb), 2, "世界"],
            [8, .int(0x02 << 24), .int(bg), 1, "e\u{301}", true],
        ]
        let line = Rows.decode(row, columns: 12)
        XCTAssertEqual(line.count, 12)
        XCTAssertEqual(line[0].text, "a")
        XCTAssertTrue(line[0].attributes.bold)
        XCTAssertEqual(line[0].foreground, .indexed(2))
        XCTAssertEqual(line[0].background, .defaultBackground)
        XCTAssertEqual(line[2].text, "")
        XCTAssertEqual(line[4].text, "世")
        XCTAssertEqual(line[4].width, 2)
        XCTAssertTrue(line[5].isContinuation)
        XCTAssertEqual(line[4].background, .rgb(0x12, 0x34, 0x56))
        XCTAssertEqual(line[6].text, "界")
        XCTAssertEqual(line[8].text, "e\u{301}")
        XCTAssertTrue(line[8].attributes.italic)
        XCTAssertEqual(line[9], .blank)
        XCTAssertEqual(Rows.text(line), "ab c世界e\u{301}")
    }

    func testXtermPalette() {
        XCTAssertTrue(TermColor.xterm(16) == (0, 0, 0))
        XCTAssertTrue(TermColor.xterm(231) == (255, 255, 255))
        XCTAssertTrue(TermColor.xterm(196) == (255, 0, 0))
        XCTAssertTrue(TermColor.xterm(232) == (8, 8, 8))
    }

    func testScreenFollowsSnapshotAndUpdates() {
        let screen = Screen()
        XCTAssertTrue(screen.apply(update: ["t": "update", "sb": 5]), "nothing to be out of step with before a snapshot")
        screen.apply(snapshot: [
            "t": "snapshot", "size": [3, 10], "sb": [[[0, .int(0x02 << 24), .int(0x04 << 24), 1, "old"]]],
            "rows": [[[0, .int(0x02 << 24), .int(0x04 << 24), 1, "one"]], [], []], "cur": [1, 2, true], "alt": false, "mouse": 0,
        ])
        XCTAssertEqual(screen.text, "old\none\n\n")
        XCTAssertEqual(screen.cursorRow, 1)
        XCTAssertEqual(screen.line(1).count, 10)

        let ok = screen.apply(update: [
            "t": "update", "sb": 2, "cur": [2, 0, false], "alt": true, "mouse": 1,
            "lines": [[[0, .int(0x02 << 24), .int(0x04 << 24), 1, "one"]]],
            "rows": [[0, [[0, .int(0x02 << 24), .int(0x04 << 24), 1, "two"]]], [2, [[0, .int(0x02 << 24), .int(0x04 << 24), 1, "$"]]]],
        ])
        XCTAssertTrue(ok)
        XCTAssertEqual(screen.text, "old\none\ntwo\n\n$")
        XCTAssertTrue(screen.alternateScreen)
        XCTAssertFalse(screen.cursorVisible)

        XCTAssertTrue(screen.apply(update: ["t": "update", "sb": 1, "lines": [-1], "cur": [0, 0, true]]))
        XCTAssertEqual(screen.scrollback.count, 1)
        XCTAssertTrue(screen.apply(update: ["t": "update", "sb": 0, "lines": [0], "cur": [0, 0, true], "size": [2, 20],
                                            "rows": [[0, []], [1, []]]]))
        XCTAssertEqual(screen.rows, 2)
        XCTAssertEqual(screen.line(0).count, 20)
        XCTAssertFalse(screen.apply(update: ["t": "update", "sb": 3, "cur": [0, 0, true]]), "out of step")
    }

    func testObservedPrompt() {
        let agent = Agent(["id": "x", "started": true, "running": true, "activity": "blocked",
                           "observation": ["source": "hook", "request": ["id": "req", "question": "Continue?",
                                "choices": [["choice": "2", "label": "Yes"]]]]])
        XCTAssertTrue(agent.needsYou)
        XCTAssertEqual(agent.message, "Continue?")
        XCTAssertEqual(agent.observation["request"]["choices"][0]["choice"].string, "2")
        XCTAssertEqual(Agent(["id": "old"]).observation, .null)
    }

    func testAgentStatus() {
        func agent(_ fields: [String: CBOR]) -> Agent {
            var meta: [String: CBOR] = ["id": "x", "agent": "claude", "started": true, "running": true]
            meta.merge(fields) { $1 }
            return Agent(.map(meta))
        }
        XCTAssertEqual(agent([:]).status, .running)
        XCTAssertEqual(agent(["busy": true]).status, .busy)
        XCTAssertEqual(agent(["attention": true]).status, .attention)
        XCTAssertEqual(agent(["started": false, "running": false]).status, .notStarted)
        XCTAssertEqual(agent(["running": false]).status, .stopped)
        XCTAssertEqual(agent(["running": false, "exit": 1]).status, .failed)
        XCTAssertEqual(agent(["running": false, "problem": 3, "detail": "claude"]).error, "claude isn't installed, or isn't on the PATH.")
        XCTAssertEqual(agent([:]).agentName, "Claude Code")
    }

    func testAgentActivity() {
        func agent(_ fields: [String: CBOR]) -> Agent {
            var meta: [String: CBOR] = ["id": "x", "agent": "claude", "started": true, "running": true]
            meta.merge(fields) { $1 }
            return Agent(.map(meta))
        }
        // An older crewd says nothing of activity: busy and attention decide.
        XCTAssertEqual(agent([:]).activity, "")
        XCTAssertEqual(agent([:]).phase, .idle)
        XCTAssertEqual(agent(["busy": true]).phase, .working)
        XCTAssertEqual(agent(["attention": true]).phase, .unread)
        // crewd 0.4 says what the agent says.
        let blocked = agent(["activity": "blocked", "kind": "permission", "msg": "Allow\n  Bash(rm -rf build)?", "busy": true])
        XCTAssertEqual(blocked.phase, .blocked)
        XCTAssertTrue(blocked.needsYou)
        XCTAssertEqual(blocked.kind, "permission")
        XCTAssertEqual(blocked.message, "Allow Bash(rm -rf build)?")
        XCTAssertEqual(blocked.status, .attention)
        XCTAssertEqual(agent(["activity": "working"]).phase, .working)
        XCTAssertEqual(agent(["activity": "idle", "busy": true]).phase, .idle, "what it says beats guessing")
        XCTAssertEqual(agent(["activity": "done", "failed": true]).phase, .failed)
        XCTAssertEqual(agent(["activity": "done", "attention": true]).phase, .unread)
        XCTAssertEqual(agent(["started": false, "running": false]).phase, .notStarted)
        XCTAssertEqual(agent(["running": false]).phase, .stopped)
        XCTAssertEqual(agent(["msg": .text(String(repeating: "a", count: 300))]).message.count, 200)

        // Newer crewd inspector fields + fallback to msg for older crewd.
        let legacyDone = agent(["activity": "done", "msg": "Open Xcode on the Mac."])
        XCTAssertEqual(legacyDone.statusText, "Open Xcode on the Mac.")
        XCTAssertEqual(legacyDone.bgTasks, 0)
        XCTAssertFalse(legacyDone.awaitingReply)

        let inspected = agent([
            "activity": "idle",
            "status": "Would you like me to forward your sidebar changes?",
            "bgTasks": 2,
            "awaitingReply": true,
            "lastActivityAt": 1_700_000_000_000,
        ])
        XCTAssertEqual(inspected.statusText, "Would you like me to forward your sidebar changes?")
        XCTAssertEqual(inspected.bgTasks, 2)
        XCTAssertTrue(inspected.awaitingReply)
        XCTAssertEqual(inspected.lastActivityAt, 1_700_000_000_000)

        // CachedHostSessions preserves statusText across relaunches.
        let snapshot = CachedHostSessions(home: "/home/dev", liveAgents: [inspected], recent: [])
        let placeholder = snapshot.agents[0].toPlaceholderAgent()
        XCTAssertEqual(placeholder.statusText, "Would you like me to forward your sidebar changes?")
    }

    func testCrewdMissingIsRecognized() {
        XCTAssertTrue(crewdIsMissing("sh: 1: exec: crewd: not found"))
        XCTAssertTrue(crewdIsMissing("zsh:1: command not found: crewd"))
        XCTAssertFalse(crewdIsMissing("Permission denied (publickey)."))
    }

    func testScreenLineVersionChangesOnlyForDirtyRows() {
        let screen = Screen()
        let fg: CBOR = .int(0x0200_0000)
        let bg: CBOR = .int(0x0400_0000)
        let rowA: CBOR = [[0, fg, bg, 1, "hello", false]]
        let rowB: CBOR = [[0, fg, bg, 1, "world", false]]
        let rowC: CBOR = [[0, fg, bg, 1, "updated", false]]

        screen.apply(snapshot: [
            "size": [3, 20],
            "sb": [],
            "rows": [rowA, rowB, []],
            "cur": [0, 0, true],
            "alt": false,
            "mouse": 0,
        ])
        let v0 = screen.lineVersion(0)
        let v1 = screen.lineVersion(1)
        let v2 = screen.lineVersion(2)
        XCTAssertGreaterThan(v0, 0)
        XCTAssertNotEqual(v0, v1)

        // Update only row 1: rows 0 and 2 keep their exact versions.
        XCTAssertTrue(screen.apply(update: [
            "lines": [],
            "rows": [[1, rowC]],
            "cur": [1, 3, true],
            "alt": false,
            "mouse": 0,
            "sb": 0,
        ]))
        XCTAssertEqual(screen.lineVersion(0), v0)
        XCTAssertNotEqual(screen.lineVersion(1), v1)
        XCTAssertEqual(screen.lineVersion(2), v2)

        // Pushing a scrollback line shifts screen row indices cleanly while keeping row versions distinct.
        let v1After = screen.lineVersion(1)
        XCTAssertTrue(screen.apply(update: [
            "lines": [rowA],
            "rows": [],
            "cur": [1, 3, true],
            "alt": false,
            "mouse": 0,
            "sb": 1,
        ]))
        XCTAssertEqual(screen.lineCount, 4)
        XCTAssertEqual(screen.lineVersion(1), v0)
        XCTAssertEqual(screen.lineVersion(2), v1After)
        XCTAssertEqual(screen.lineVersion(3), v2)
    }

    func testConnectionCoalescesScreenCallbacksWithinSingleRead() {
        final class FakeTransport: Transport {
            var onReceive: (([UInt8]) -> Void)?
            var onClose: ((String?) -> Void)?
            func start(onReceive: @escaping ([UInt8]) -> Void, onClose: @escaping (String?) -> Void) {
                self.onReceive = onReceive
                self.onClose = onClose
            }
            func send(_ bytes: [UInt8]) {}
            func close() {}
        }

        let transport = FakeTransport()
        let queue = DispatchQueue(label: "test-coalesce")
        let conn = Connection(queue: queue) { transport }
        var screenCalls = 0
        conn.onScreen = { _ in screenCalls += 1 }

        queue.sync {
            conn.connect()
            conn.attach("a1", rows: 2, columns: 10)
        }

        let fg: CBOR = .int(0x0200_0000)
        let bg: CBOR = .int(0x0400_0000)
        let row1: CBOR = [[0, fg, bg, 1, "one", false]]
        let row2: CBOR = [[0, fg, bg, 1, "two", false]]
        let snap: CBOR = [
            "t": "snapshot", "id": "a1", "size": [2, 10], "sb": [],
            "rows": [row1, []], "cur": [0, 3, true], "alt": false, "mouse": 0,
        ]
        let upd1: CBOR = [
            "t": "update", "id": "a1", "lines": [], "rows": [[0, row2]],
            "cur": [0, 3, true], "alt": false, "mouse": 0, "sb": 0,
        ]
        let upd2: CBOR = [
            "t": "update", "id": "a1", "lines": [], "rows": [[1, row1]],
            "cur": [1, 3, true], "alt": false, "mouse": 0, "sb": 0,
        ]
        // Send snapshot + two rapid updates in one chunk: should fire onScreen ONCE.
        let combined = Frame.encode(snap) + Frame.encode(upd1) + Frame.encode(upd2)
        transport.onReceive?(combined)
        queue.sync {}

        XCTAssertEqual(screenCalls, 1)
        XCTAssertEqual(queue.sync { conn.screens["a1"]?.screenText }, "two\none")
    }
}
