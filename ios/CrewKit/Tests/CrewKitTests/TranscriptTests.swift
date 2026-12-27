@testable import CrewKit
import Foundation
import XCTest

final class TranscriptModelTests: XCTestCase {
    func testGroupsTurnsPairsToolsAndTracksFiles() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = t0.addingTimeInterval(5)
        let t2 = t0.addingTimeInterval(15)
        let t3 = t0.addingTimeInterval(45)

        let items: [TranscriptItem] = [
            TranscriptItem(id: "c-1", kind: .user, timestamp: t0, text: "Fix the iOS view"),
            TranscriptItem(id: "c-2", kind: .thinking, timestamp: t1, text: "Inspecting AgentView first."),
            TranscriptItem(id: "c-3", kind: .assistant, timestamp: t1, text: "Let me check AgentView."),
            TranscriptItem(
                id: "c-4", kind: .toolCall, timestamp: t1,
                tool: "Read", callID: "call-1", summary: "AgentView.swift",
                category: .read, files: ["/home/dev/Code/crew/ios/Crew/Views/AgentView.swift"], input: "file_path: AgentView.swift"
            ),
            TranscriptItem(id: "c-5", kind: .toolResult, timestamp: t2, text: "struct AgentView...", callID: "call-1"),
            TranscriptItem(
                id: "c-6", kind: .toolCall, timestamp: t2,
                tool: "Edit", callID: "call-2", summary: "AgentView.swift",
                category: .edit, files: ["/home/dev/Code/crew/ios/Crew/Views/AgentView.swift"], input: "file_path: AgentView.swift"
            ),
            TranscriptItem(id: "c-7", kind: .toolResult, timestamp: t2, text: "Updated", callID: "call-2"),
            TranscriptItem(
                id: "c-8", kind: .toolCall, timestamp: t2,
                tool: "Bash", callID: "call-3", summary: "swift test",
                category: .command, input: "swift test"
            ),
            TranscriptItem(id: "c-9", kind: .toolResult, timestamp: t3, text: "exit 1", callID: "call-3", isError: true),
            TranscriptItem(id: "c-10", kind: .assistant, timestamp: t3, text: "Updated AgentView, but swift test failed."),
        ]

        let turns = TranscriptTurn.group(items: items, agentIsWorking: false)
        XCTAssertEqual(turns.count, 1)
        let turn = turns[0]
        XCTAssertEqual(turn.userPrompt, "Fix the iOS view")
        XCTAssertEqual(turn.finalResponse, "Updated AgentView, but swift test failed.")
        XCTAssertEqual(turn.toolCount, 3)
        XCTAssertEqual(turn.thinkingCount, 1)
        XCTAssertTrue(turn.hasErrors)
        XCTAssertFalse(turn.isActive)
        XCTAssertEqual(turn.editedFiles, ["AgentView.swift"])
        XCTAssertEqual(turn.allFiles, ["AgentView.swift"])
        XCTAssertEqual(turn.durationLabel, "45s")
        XCTAssertEqual(turn.collapsedSummary, "3 tools · 1 file edited · with errors")

        // Intermediate assistant text before tools becomes commentary, not finalResponse.
        XCTAssertTrue(turn.steps.contains {
            if case .commentary(_, let text, _) = $0 { return text == "Let me check AgentView." }
            return false
        })
        // Tool call + result paired with error preserved.
        let bashStep = turn.steps.compactMap { step -> ToolExecution? in
            if case .tool(let e) = step, e.tool == "Bash" { return e }
            return nil
        }.first
        XCTAssertEqual(bashStep?.output, "exit 1")
        XCTAssertEqual(bashStep?.isComplete, true)
        XCTAssertEqual(bashStep?.isError, true)
    }

    func testActiveTurnKeepsRunningToolAndLiveLabel() {
        let items: [TranscriptItem] = [
            TranscriptItem(id: "a-1", kind: .user, text: "Run tests"),
            TranscriptItem(id: "a-2", kind: .thinking, text: "Running suite"),
            TranscriptItem(id: "a-3", kind: .toolCall, tool: "run_command", callID: "agy-1-0",
                           summary: "Run Swift tests", category: .command, input: "swift test"),
        ]

        let active = TranscriptTurn.group(items: items, agentIsWorking: true)
        XCTAssertEqual(active.count, 1)
        XCTAssertTrue(active[0].isActive)
        XCTAssertEqual(active[0].liveActivityLabel, "Run Swift tests")
        if case .tool(let exec) = active[0].steps.last {
            XCTAssertFalse(exec.isComplete)
        } else {
            XCTFail("Expected trailing tool step")
        }

        // Once the agent finishes, incomplete tools settle so spinners stop.
        let settled = TranscriptTurn.group(items: items, agentIsWorking: false)
        XCTAssertFalse(settled[0].isActive)
        if case .tool(let exec) = settled[0].steps.last {
            XCTAssertTrue(exec.isComplete)
        } else {
            XCTFail("Expected trailing tool step")
        }
    }

    func testTranscriptStateDeduplicatesAppends() {
        var state = TranscriptState()
        state.applySnapshot([
            "available": true,
            "source": "claude",
            "items": [
                ["id": "claude-1", "kind": "user", "text": "Hello"],
            ],
        ])
        XCTAssertTrue(state.loaded)
        XCTAssertTrue(state.available)
        XCTAssertEqual(state.items.count, 1)

        state.applyAppend([
            "items": [
                ["id": "claude-1", "kind": "user", "text": "Hello"],
                ["id": "claude-2", "kind": "assistant", "text": "Hi there!"],
            ],
        ])
        XCTAssertEqual(state.items.map(\.id), ["claude-1", "claude-2"])
    }

    func testExtractsUserImagesFromCBORPathsAndLegacyTags() {
        var state = TranscriptState()
        state.applySnapshot([
            "available": true,
            "source": "agy",
            "items": [
                [
                    "id": "agy-1",
                    "kind": "user",
                    "text": "Check this screenshot",
                    "images": ["/home/dev/.gemini/antigravity-cli/brain/1/uploaded_media_1.jpg"],
                ],
                [
                    "id": "agy-2",
                    "kind": "user",
                    "text": "/tmp/crew-paste-aaa.jpg /tmp/crew-paste-bbb.png compare these two",
                ],
                [
                    "id": "claude-3",
                    "kind": "user",
                    "text": "[2 images]\nLook at these",
                ],
                [
                    "id": "claude-4",
                    "kind": "user",
                    "text": "[Image]",
                ],
            ],
        ])

        let turns = TranscriptTurn.group(items: state.items, agentIsWorking: false)
        XCTAssertEqual(turns.count, 4)

        XCTAssertEqual(turns[0].userPrompt, "Check this screenshot")
        XCTAssertEqual(turns[0].userImages, ["/home/dev/.gemini/antigravity-cli/brain/1/uploaded_media_1.jpg"])

        XCTAssertEqual(turns[1].userPrompt, "compare these two")
        XCTAssertEqual(turns[1].userImages, ["/tmp/crew-paste-aaa.jpg", "/tmp/crew-paste-bbb.png"])

        XCTAssertEqual(turns[2].userPrompt, "Look at these")
        XCTAssertEqual(turns[2].userImages, ["image", "image"])

        XCTAssertNil(turns[3].userPrompt)
        XCTAssertEqual(turns[3].userImages, ["image"])
    }
}

#if os(macOS) || os(Linux)
final class CrewdTranscriptIntegrationTests: XCTestCase {
    private var folder: URL!
    private var queue: DispatchQueue!
    private var connection: Connection!

    static let idleAgent = #"while IFS= read -r line; do :; done"#

    override func setUpWithError() throws {
        guard let crewd = ProcessInfo.processInfo.environment["CREWD"], !crewd.isEmpty else {
            throw XCTSkip("Set CREWD to a crewd binary to test against it.")
        }
        signal(SIGPIPE, SIG_IGN)
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("crewkit-tr-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("project"), withIntermediateDirectories: true)
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = folder.path
        environment["CLAUDE_CONFIG_DIR"] = folder.appendingPathComponent(".claude").path
        environment["CODEX_HOME"] = folder.appendingPathComponent(".codex").path
        environment["ANTIGRAVITY_APP_DATA_DIR"] = folder.appendingPathComponent(".agy").path
        environment["CREW_SOCKET"] = folder.appendingPathComponent("crewd.sock").path
        environment["CREW_STATE"] = folder.appendingPathComponent("state").path
        environment["CREW_SCOPE"] = "0"
        environment["CREW_PROGRAM_CLAUDE"] = Self.idleAgent
        environment["CREW_PROGRAM_CODEX"] = Self.idleAgent
        environment["CREW_PROGRAM_AGY"] = Self.idleAgent
        queue = DispatchQueue(label: "crewkit-transcript-test")
        connection = Connection(queue: queue) { ProcessTransport(executable: crewd, environment: environment) }
    }

    override func tearDown() {
        if let connection, let queue {
            queue.sync { connection.shutdown() }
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
            Thread.sleep(forTimeInterval: 0.03)
        }
        XCTFail("Timed out waiting for \(what)")
    }

    private func create(agent: String, directory: String = "~/project") -> String {
        var result: Result<String, CreateProblem>?
        on { connection.create(agent: agent, directory: directory) { result = $0 } }
        wait("create \(agent)") { result != nil }
        guard case .success(let id)? = result else {
            XCTFail("create \(agent) failed: \(String(describing: result))")
            return ""
        }
        return id
    }

    func testStreamsClaudeTranscriptSnapshotAndIncrementalAppend() throws {
        on { connection.connect() }
        wait("welcome") { connection.isConnected }
        XCTAssertEqual(on { connection.welcome?.supportsTranscript }, true)

        let id = create(agent: "claude")
        on { connection.watchTranscript(id) }
        wait("initial empty snapshot") { connection.transcripts[id]?.loaded == true }
        XCTAssertEqual(on { connection.transcripts[id]?.available }, false)

        // Write a realistic Claude Code JSONL file for this session id.
        let projectDir = folder.appendingPathComponent(".claude/projects/-tmp-project")
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        let jsonl = projectDir.appendingPathComponent("\(id).jsonl")
        let initialLines = [
            #"{"type":"user","timestamp":"2026-12-16T10:00:00Z","message":{"role":"user","content":"Check AgentView.swift"}}"#,
            #"{"type":"assistant","timestamp":"2026-12-16T10:00:02Z","message":{"role":"assistant","content":[{"type":"thinking","thinking":"Reading the view file."},{"type":"tool_use","id":"toolu_1","name":"Edit","input":{"file_path":"/repo/ios/Crew/Views/AgentView.swift","old_string":"a","new_string":"b"}}]}}"#,
            #"{"type":"user","timestamp":"2026-12-16T10:00:03Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"File edited successfully."}]}}"#,
            #"{"type":"assistant","timestamp":"2026-12-16T10:00:05Z","message":{"role":"assistant","content":[{"type":"text","text":"All done with AgentView."}]}}"#,
        ].joined(separator: "\n") + "\n"
        try initialLines.write(to: jsonl, atomically: true, encoding: .utf8)

        wait("claude transcript available") {
            connection.transcripts[id]?.available == true && (connection.transcripts[id]?.items.count ?? 0) == 5
        }
        let state = on { connection.transcripts[id]! }
        XCTAssertEqual(state.source, "claude")
        let turns = TranscriptTurn.group(items: state.items, agentIsWorking: false)
        XCTAssertEqual(turns.count, 1)
        XCTAssertEqual(turns[0].userPrompt, "Check AgentView.swift")
        XCTAssertEqual(turns[0].editedFiles, ["AgentView.swift"])
        XCTAssertEqual(turns[0].finalResponse, "All done with AgentView.")

        // Append a second turn (split across a partial write, then newline completion) and verify incremental delivery.
        let fh = try FileHandle(forWritingTo: jsonl)
        fh.seekToEndOfFile()
        let partial = #"{"type":"user","timestamp":"2026-12-16T10:01:00Z","message":{"role":"user","content":"Now run "#
        fh.write(Data(partial.utf8))
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(on { connection.transcripts[id]?.items.count }, 5) // partial line ignored until \n

        let rest = #"tests 🚀"}}"# + "\n"
            + #"{"type":"assistant","timestamp":"2026-12-16T10:01:02Z","message":{"role":"assistant","content":[{"type":"text","text":"Tests passed."}]}}"# + "\n"
        fh.write(Data(rest.utf8))
        try fh.close()

        wait("incremental append") { (connection.transcripts[id]?.items.count ?? 0) == 7 }
        let turns2 = TranscriptTurn.group(items: on { connection.transcripts[id]!.items }, agentIsWorking: false)
        XCTAssertEqual(turns2.count, 2)
        XCTAssertEqual(turns2[1].userPrompt, "Now run tests 🚀")
        XCTAssertEqual(turns2[1].finalResponse, "Tests passed.")

        on { connection.unwatchTranscript(id) }
        XCTAssertNil(on { connection.transcripts[id] })
    }

    func testStreamsCodexAndAgyTranscripts() throws {
        on { connection.connect() }
        wait("welcome") { connection.isConnected }

        // 1. Codex: start agent, write rollout file matching folder + timestamp, verify discovery + streaming.
        let codexId = create(agent: "codex")
        on {
            connection.attach(codexId, rows: 10, columns: 40)
            connection.watchTranscript(codexId)
        }
        wait("codex running") { connection.agent(codexId)?.running == true }

        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyy/MM/dd"
        let todayPath = fmt.string(from: Date())
        let isoFmt = ISO8601DateFormatter()
        isoFmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let nowIso = isoFmt.string(from: Date())
        let projectReal = folder.appendingPathComponent("project").resolvingSymlinksInPath().path
        let codexConv = "01a27ede-0000-7000-8000-000000000001"
        let codexDir = folder.appendingPathComponent(".codex/sessions/\(todayPath)")
        try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)
        let rollout = codexDir.appendingPathComponent("rollout-2026-12-16T00-00-00-\(codexConv).jsonl")
        let codexLines = [
            #"{"type":"session_meta","timestamp":"\#(nowIso)","payload":{"id":"\#(codexConv)","timestamp":"\#(nowIso)","cwd":"\#(projectReal)"}}"#,
            #"{"type":"event_msg","timestamp":"\#(nowIso)","payload":{"type":"item_completed","item":{"type":"UserMessage","content":[{"type":"local_image","path":"/tmp/crew-paste-codex1.jpg"},{"type":"text","text":"Patch the daemon"}]}}}"#,
            #"{"type":"response_item","timestamp":"\#(nowIso)","payload":{"type":"message","role":"user","content":[{"type":"input_image","image_url":"data:image/jpeg;base64,AAAA"},{"type":"input_text","text":"Patch the daemon"}]}}"#,
            #"{"type":"response_item","timestamp":"\#(nowIso)","payload":{"type":"reasoning","summary":[{"type":"summary_text","text":"Checking crewd/daemon.cpp"}]}}"#,
            #"{"type":"response_item","timestamp":"\#(nowIso)","payload":{"type":"custom_tool_call","call_id":"call_p1","name":"apply_patch","input":"*** Begin Patch\n*** Update File: crewd/daemon.cpp\n*** End Patch"}}"#,
            #"{"type":"response_item","timestamp":"\#(nowIso)","payload":{"type":"custom_tool_call_output","call_id":"call_p1","output":"Success"}}"#,
            #"{"type":"response_item","timestamp":"\#(nowIso)","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Patched daemon.cpp cleanly."}]}}"#,
        ].joined(separator: "\n") + "\n"
        try codexLines.write(to: rollout, atomically: true, encoding: .utf8)

        wait("codex transcript streamed", timeout: 10) {
            connection.transcripts[codexId]?.available == true && (connection.transcripts[codexId]?.items.count ?? 0) == 5
        }
        let codexTurns = TranscriptTurn.group(items: on { connection.transcripts[codexId]!.items }, agentIsWorking: false)
        XCTAssertEqual(codexTurns.count, 1)
        XCTAssertEqual(codexTurns[0].userPrompt, "Patch the daemon")
        XCTAssertEqual(codexTurns[0].userImages, ["/tmp/crew-paste-codex1.jpg"])
        XCTAssertEqual(codexTurns[0].editedFiles, ["daemon.cpp"])
        XCTAssertEqual(codexTurns[0].finalResponse, "Patched daemon.cpp cleanly.")

        // 2. Agy: start agent, write history.jsonl + transcript.jsonl, verify discovery + streaming.
        let agyId = create(agent: "agy")
        on {
            connection.attach(agyId, rows: 10, columns: 40)
            connection.watchTranscript(agyId)
        }
        wait("agy running") { connection.agent(agyId)?.running == true }

        let agyConv = "11111111-2222-3333-4444-555555555555"
        let agyRoot = folder.appendingPathComponent(".agy")
        let agyLogs = agyRoot.appendingPathComponent("brain/\(agyConv)/.system_generated/logs")
        try FileManager.default.createDirectory(at: agyLogs, withIntermediateDirectories: true)
        let agyTranscript = agyLogs.appendingPathComponent("transcript.jsonl")
        let agyLines = [
            #"{"step_index":0,"type":"USER_INPUT","created_at":"2026-12-16T10:00:00Z","content":"<USER_REQUEST>\nBuild the iOS feed\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nnow\n</ADDITIONAL_METADATA>","media":[{"mime_type":"image/jpeg","uri":"/tmp/uploaded_media_1.jpg"}]}"#,
            #"{"step_index":1,"type":"PLANNER_RESPONSE","created_at":"2026-12-16T10:00:02Z","thinking":"Designing SwiftUI views","tool_calls":[{"name":"write_file","args":{"Path":"\"/repo/ios/Crew/Views/SessionFeedViews.swift\""}}]}"#,
            #"{"step_index":2,"type":"GENERIC","created_at":"2026-12-16T10:00:03Z","exit_code":0,"content":"Created At: 2026-12-16T10:00:03Z\nCompleted At: 2026-12-16T10:00:03Z\nCreated file."}"#,
            #"{"step_index":3,"type":"PLANNER_RESPONSE","created_at":"2026-12-16T10:00:04Z","content":"Built both Chat and Turns views."}"#,
        ].joined(separator: "\n") + "\n"
        try agyLines.write(to: agyTranscript, atomically: true, encoding: .utf8)

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let historyLine = #"{"conversationId":"\#(agyConv)","timestamp":\#(nowMs),"workspace":"\#(projectReal)"}"# + "\n"
        try historyLine.write(to: agyRoot.appendingPathComponent("history.jsonl"), atomically: true, encoding: .utf8)

        wait("agy transcript streamed", timeout: 10) {
            connection.transcripts[agyId]?.available == true && (connection.transcripts[agyId]?.items.count ?? 0) == 5
        }
        let agyTurns = TranscriptTurn.group(items: on { connection.transcripts[agyId]!.items }, agentIsWorking: false)
        XCTAssertEqual(agyTurns.count, 1)
        XCTAssertEqual(agyTurns[0].userPrompt, "Build the iOS feed")
        XCTAssertEqual(agyTurns[0].userImages, ["/tmp/uploaded_media_1.jpg"])
        XCTAssertEqual(agyTurns[0].editedFiles, ["SessionFeedViews.swift"])
        XCTAssertEqual(agyTurns[0].finalResponse, "Built both Chat and Turns views.")
    }

    func testExtractsUploadedVideoPathsFromUserPrompt() {
        let res = TranscriptTurn.extractUserPromptAndImages(
            text: "/tmp/crew-paste-clip1.mp4 /tmp/crew-paste-clip2.mov check this bug repro",
            images: []
        )
        XCTAssertEqual(res.prompt, "check this bug repro")
        XCTAssertEqual(res.images, ["/tmp/crew-paste-clip1.mp4", "/tmp/crew-paste-clip2.mov"])
        XCTAssertTrue(TranscriptTurn.isVideoPath("/tmp/crew-paste-clip1.mp4"))
        XCTAssertTrue(TranscriptTurn.isVideoPath("/tmp/crew-paste-clip2.mov"))
        XCTAssertTrue(TranscriptTurn.isVideoPath("/tmp/crew-paste-clip3.webm"))
        XCTAssertFalse(TranscriptTurn.isVideoPath("/tmp/crew-paste-shot.jpg"))
        XCTAssertTrue(TranscriptTurn.isVideoMime("video/mp4"))
        XCTAssertFalse(TranscriptTurn.isVideoMime("image/jpeg"))
    }
}
#endif
