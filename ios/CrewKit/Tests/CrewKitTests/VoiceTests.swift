@testable import CrewKit
import Foundation
import XCTest

/// The repository's share/voice, which the desktop app tests against too.
private let shareVoice = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("share/voice")

final class VoiceCasesTests: XCTestCase {
    private func cases() throws -> JSON {
        try JSON.parse(Data(contentsOf: shareVoice.appendingPathComponent("cases.json")))
    }

    func testNamesMatchAsCasesSay() throws {
        let cases = try cases()
        let candidates = cases["agents"].array.map {
            NameMatcher.Candidate(id: $0["id"].string!, name: $0["name"].string!, folder: $0["folder"].string!,
                                  computer: $0["computer"].string!)
        }
        XCTAssertFalse(cases["match"].array.isEmpty)
        for test in cases["match"].array {
            let spoken = test[0].string!
            let got = NameMatcher.match(spoken, in: candidates)
            switch test[1] {
            case .null: XCTAssertEqual(got, .none, spoken)
            case .string("ambiguous"):
                guard case .ambiguous = got else { return XCTFail("\(spoken): \(got)") }
            case .string(let id): XCTAssertEqual(got, .agent(id), spoken)
            default: XCTFail("bad case \(test)")
            }
        }
    }

    func testDestructiveAsCasesSay() throws {
        let cases = try cases()
        XCTAssertFalse(cases["destructive"].array.isEmpty)
        for test in cases["destructive"].array {
            XCTAssertEqual(Destructive.isDestructive(test[0].string!), test[1].bool!, test[0].string!)
        }
    }

    func testMoreDestructive() {
        for text in ["git push origin main --force-with-lease", "rm -R node_modules", "rm build -rf", "delete the logs folder",
                     "Bash(terraform destroy -auto-approve)", "cargo publish", "twine upload dist/*", "DROP DATABASE prod",
                     "TRUNCATE TABLE users", "git clean -f", "git branch -d merged"] {
            XCTAssertTrue(Destructive.isDestructive(text), text)
        }
        for text in ["git branch feature", "rmdir_safe", "permission to read", "Bash(npm test)", "git push"] {
            XCTAssertFalse(Destructive.isDestructive(text), text)
        }
    }

    func testDeclarationsAreSpecsVerbatim() throws {
        let spec = try String(contentsOf: shareVoice.appendingPathComponent("SPEC.md"), encoding: .utf8)
        guard let start = spec.range(of: "Declarations, given to the model verbatim"),
              let open = spec.range(of: "```json\n", range: start.upperBound..<spec.endIndex),
              let close = spec.range(of: "```", range: open.upperBound..<spec.endIndex) else {
            return XCTFail("SPEC.md has no declarations block")
        }
        let block = try JSON.parse(String(spec[open.upperBound..<close.lowerBound]))
        XCTAssertEqual(GeminiLive.toolDeclarations, block)
        XCTAssertEqual(GeminiLive.declarations(fromSpec: spec), block)
        XCTAssertNil(GeminiLive.declarations(fromSpec: "no block"))
        XCTAssertEqual(block.array.map { $0["name"].string! }, ["list_agents", "read", "say", "answer", "focus", "close", "create", "config", "notify_user"])
        for tool in block.array { XCTAssertEqual(tool["behavior"], "NON_BLOCKING") }
    }

    func testPromptIsThere() throws {
        let prompt = try String(contentsOf: shareVoice.appendingPathComponent("prompt.md"), encoding: .utf8)
        XCTAssertTrue(prompt.contains("[crew]"))
    }
}

final class GeminiLiveTests: XCTestCase {
    func testJSONRoundTrips() throws {
        let value: JSON = ["a": [1, 2.5, "x\"\n\u{1}é🚀", true, false, nil], "b": [:], "c": []]
        XCTAssertEqual(try JSON.parse(value.text), value)
        XCTAssertEqual(try JSON.parse(#"{"s": "é🚀\/", "n": -1.5e2, "t": true}"#),
                       ["s": "é🚀/", "n": -150, "t": true])
        XCTAssertThrowsError(try JSON.parse("{\"a\": }"))
        XCTAssertThrowsError(try JSON.parse("[1, 2"))
        XCTAssertEqual(JSON(true).text, "true")
        XCTAssertEqual(JSON(1).text, "1")
    }

    func testSetupMessage() {
        let setup = GeminiLive.setup(instruction: "prompt\n\nAgents right now: none.", voice: "Kore",
                                     vocabulary: ["crew", "auneme"], handle: nil)["setup"]
        XCTAssertEqual(setup["model"], "models/gemini-4-live")
        XCTAssertEqual(setup["generationConfig"]["responseModalities"], ["AUDIO"])
        XCTAssertEqual(setup["generationConfig"]["thinkingConfig"]["thinkingLevel"], "MINIMAL")
        XCTAssertEqual(setup["generationConfig"]["speechConfig"]["voiceConfig"]["prebuiltVoiceConfig"]["voiceName"], "Kore")
        XCTAssertEqual(setup["realtimeInputConfig"]["automaticActivityDetection"]["silenceDurationMs"], 350)
        XCTAssertEqual(setup["realtimeInputConfig"]["automaticActivityDetection"]["endOfSpeechSensitivity"], "END_SENSITIVITY_HIGH")
        XCTAssertEqual(setup["systemInstruction"]["parts"][0]["text"], "prompt\n\nAgents right now: none.")
        XCTAssertEqual(setup["tools"][0]["functionDeclarations"].array.count, 9)
        for decl in GeminiLive.textDeclarations().array {
            XCTAssertTrue(decl["behavior"].isNull)
        }
        XCTAssertEqual(setup["inputAudioTranscription"]["customVocabulary"], ["crew", "auneme"])
        XCTAssertEqual(setup["outputAudioTranscription"], [:])
        XCTAssertEqual(setup["sessionResumption"], [:])
        XCTAssertEqual(setup["contextWindowCompression"], ["slidingWindow": [:]])
        let resumed = GeminiLive.setup(instruction: "", voice: "", vocabulary: [], handle: "h1")["setup"]
        XCTAssertEqual(resumed["sessionResumption"], ["handle": "h1"])
        XCTAssertEqual(resumed["generationConfig"]["speechConfig"]["voiceConfig"]["prebuiltVoiceConfig"]["voiceName"], "Puck")
        let danish = GeminiLive.setup(instruction: "", voice: "", vocabulary: [], handle: nil, language: "da-DK")["setup"]
        XCTAssertEqual(danish["generationConfig"]["speechConfig"]["languageCode"], "da-DK")
        XCTAssertEqual(danish["inputAudioTranscription"]["languageCodes"], ["da-DK"])
    }

    func testChosenLanguage() {
        XCTAssertEqual(GeminiLive.language(code: "da-DK").name, "Danish")
        XCTAssertEqual(GeminiLive.language(code: "en-GB").code, "en-GB")
        XCTAssertEqual(GeminiLive.language(Locale(identifier: "pt_BR")).code, "pt-BR")
        XCTAssertTrue(GeminiLive.languages.contains("en-US"))
    }

    func testClientMessages() {
        XCTAssertEqual(GeminiLive.audio(Data([1, 2, 3])),
                       ["realtimeInput": ["audio": ["mimeType": "audio/pcm;rate=16000", "data": "AQID"]]])
        XCTAssertEqual(GeminiLive.audioStreamEnd.text, #"{"realtimeInput":{"audioStreamEnd":true}}"#)
        XCTAssertEqual(GeminiLive.text("[crew] x").text,
                       #"{"clientContent":{"turnComplete":true,"turns":[{"parts":[{"text":"[crew] x"}],"role":"user"}]}}"#)
        XCTAssertEqual(GeminiLive.toolResponse(id: "c1", name: "read", response: ["ok": true]).text,
                       #"{"toolResponse":{"functionResponses":[{"id":"c1","name":"read","response":{"ok":true},"scheduling":"WHEN_IDLE"}]}}"#)
    }

    func testServerMessages() throws {
        func events(_ text: String) throws -> [GeminiLive.Event] { try GeminiLive.events(Data(text.utf8)) }
        XCTAssertEqual(try events(#"{"setupComplete": {}}"#), [.setupComplete])
        XCTAssertEqual(try events("{}"), [])
        XCTAssertEqual(try events(#"{"serverContent": {}}"#), [])
        XCTAssertEqual(try events(#"""
            {"serverContent": {"modelTurn": {"parts": [{"inlineData": {"mimeType": "audio/pcm;rate=24000", "data": "AAEC"}}],
             "role": "model"}, "outputTranscription": {"text": "The crew is "}}}
            """#), [.audio(Data([0, 1, 2])), .outputTranscription("The crew is ")])
        XCTAssertEqual(try events(#"{"serverContent": {"inputTranscription": {"text": "approve it"}}}"#),
                       [.inputTranscription("approve it")])
        XCTAssertEqual(try events(#"{"serverContent": {"interrupted": true}}"#), [.interrupted])
        XCTAssertEqual(try events(#"{"serverContent": {"generationComplete": true}}"#), [.generationComplete])
        XCTAssertEqual(try events(#"{"serverContent": {"turnComplete": true}, "usageMetadata": {"totalTokenCount": 147}}"#),
                       [.turnComplete])
        XCTAssertEqual(try events(#"{"toolCall": {"functionCalls": [{"name": "list_agents", "args": {}, "id": "call_1"}]}}"#),
                       [.toolCall([.init(id: "call_1", name: "list_agents", args: [:])])])
        XCTAssertEqual(try events(#"{"toolCallCancellation": {"ids": ["call_1"]}}"#), [.toolCallCancellation(["call_1"])])
        XCTAssertEqual(try events(#"{"sessionResumptionUpdate": {"newHandle": "b97d", "resumable": true}}"#),
                       [.resumptionHandle("b97d")])
        XCTAssertEqual(try events(#"{"sessionResumptionUpdate": {"resumable": false}}"#), [])
        XCTAssertEqual(try events(#"{"goAway": {"timeLeft": "10s"}}"#), [.goAway])
    }
}

// MARK: Fakes

final class FakeSocket: VoiceSocket {
    var sent: [JSON] = []
    var closed = false
    private var onMessage: ((Data) -> Void)?
    private var onClose: ((Int?, String?) -> Void)?

    func open(onMessage: @escaping (Data) -> Void, onClose: @escaping (Int?, String?) -> Void) {
        self.onMessage = onMessage
        self.onClose = onClose
    }

    func send(_ text: String) { sent.append(try! JSON.parse(text)) }
    func close() { closed = true }

    /// The server says something; binary or text, it's JSON either way.
    func server(_ text: String) { onMessage?(Data(text.utf8)) }
    func serverCloses(_ code: Int?, _ reason: String?) { onClose?(code, reason) }

    func sent(_ key: String) -> [JSON] { sent.filter { $0.contains(key) } }
}

class FakeAgents: VoiceAgentSource {
    var voiceAgents: [VoiceAgent] = []
    var voiceComputers: [VoiceComputer] = []
    var focusedAgent: String?
    var screens: [String: [String]] = [:]
    var typed: [(String, String)] = []
    var pressed: [(String, AnswerInput)] = []
    var focused: [String] = []
    var closed: [String] = []
    var created: [(computerId: String, agent: String, folder: String, name: String, skip: Bool)] = []
    var createError: String?
    var desktopConfig: JSON = CrewConfig.defaults(for: "desktop")
    var iosConfig: JSON = CrewConfig.defaults(for: "ios")
    var notifications: [(title: String, message: String, target: String)] = []

    func readScreen(_ id: String, completion: @escaping ([String]?) -> Void) { completion(screens[id]) }
    func type(_ id: String, _ text: String) { typed.append((id, text)) }
    func submit(_ id: String, request: String, choice: String, completion: @escaping (Bool) -> Void) {
        guard request == "pending-" + id, ["yes", "no", "1", "2"].contains(choice) else { return completion(false) }
        pressed.append((id, .characters(choice)))
        completion(true)
    }
    func press(_ id: String, _ input: AnswerInput) { pressed.append((id, input)) }
    func focus(_ id: String) {
        focused.append(id)
        focusedAgent = id
    }
    func close(_ id: String) { closed.append(id) }
    func createAgent(computerId: String, agent: String, folder: String, name: String, skipPermissions: Bool,
                     completion: @escaping (VoiceCreateResult) -> Void) {
        created.append((computerId, agent, folder, name, skipPermissions))
        if let createError { return completion(.failed(createError)) }
        let effective = name.isEmpty ? NameMatcher.basename(folder.isEmpty ? "~" : folder) : name
        completion(.created(effective))
    }

    func config(action: String, target: String, key: String, value: JSON) -> JSON {
        let outcome = CrewConfig.handleRequest(
            action: action, target: target, key: key, value: value,
            desktop: desktopConfig, ios: iosConfig
        )
        if let d = outcome.updatedDesktop { desktopConfig = d }
        if let i = outcome.updatedIos { iosConfig = i }
        return outcome.response
    }

    func notifyUser(title: String, message: String, target: String) -> JSON {
        notifications.append((title, message, target))
        return ["ok": true, "id": "notif-1", "target": .string(target)]
    }

    func set(_ id: String, _ state: VoiceAgent.State, question: String = "") {
        let index = voiceAgents.firstIndex { $0.id == id }!
        voiceAgents[index].observation = ["request": ["id": .string("pending-" + id)]]
        voiceAgents[index].state = state
        voiceAgents[index].question = question
    }

    static func standard() -> FakeAgents {
        let agents = FakeAgents()
        agents.voiceAgents = [
            VoiceAgent(id: "o/1", name: "crew", agent: "Claude Code", folder: "~/Work/crew", computer: "omarchy", state: .working),
            VoiceAgent(id: "o/2", name: "auneme", agent: "Codex", folder: "~/Work/auneme", computer: "omarchy", state: .idle),
            VoiceAgent(id: "o/3", name: "monorepo", agent: "Claude Code", folder: "~/src/monorepo", computer: "omarchy", state: .idle),
            VoiceAgent(id: "d/1", name: "monorepo", agent: "Codex", folder: "~/src/monorepo", computer: "devbox", state: .idle),
            VoiceAgent(id: "d/2", name: "fulldna", agent: "agy", folder: "~/Work/fulldna", computer: "devbox", state: .notStarted),
        ]
        return agents
    }
}

final class Clock {
    var time = Date(timeIntervalSince1970: 1_000_000)
    var scheduled: [(at: Date, block: () -> Void)] = []

    func advance(_ seconds: TimeInterval) {
        time += seconds
        let due = scheduled.filter { $0.at <= time }
        scheduled.removeAll { $0.at <= time }
        for item in due { item.block() }
    }
}

// MARK: Tools

final class VoiceToolsTests: XCTestCase {
    private var agents: FakeAgents!
    private var clock: Clock!
    private var tools: VoiceTools!

    override func setUp() {
        agents = FakeAgents.standard()
        clock = Clock()
        tools = VoiceTools(source: agents, now: { [unowned self] in self.clock.time })
    }

    private func run(_ name: String, _ args: JSON = [:]) -> JSON {
        var result: JSON?
        tools.run(name, args) { result = $0 }
        return result ?? ["error": "no reply"]
    }

    func testListAgents() {
        agents.set("o/2", .needsYou, question: "Allow Bash(rm -rf build)?")
        agents.focusedAgent = "o/1"
        let list = run("list_agents")["agents"].array
        XCTAssertEqual(list.count, 5)
        XCTAssertEqual(list[0], ["name": "crew", "agent": "Claude Code", "folder": "~/Work/crew", "computer": "omarchy",
                                 "state": "working", "focused": true])
        XCTAssertEqual(list[1]["question"], "Allow Bash(rm -rf build)?")
        XCTAssertEqual(list[1]["state"], "needs you")
        XCTAssertEqual(list[4]["state"], "not started")
        XCTAssertEqual(tools.roster(), "Agents right now: crew (Claude Code, ~/Work/crew, on omarchy): working (on screen); "
            + "auneme (Codex, ~/Work/auneme, on omarchy): needs you: \"Allow Bash(rm -rf build)?\"; "
            + "monorepo (Claude Code, ~/src/monorepo, on omarchy): idle; monorepo (Codex, ~/src/monorepo, on devbox): idle; "
            + "fulldna (agy, ~/Work/fulldna, on devbox): not started")
        XCTAssertEqual(tools.vocabulary(), ["crew", "omarchy", "auneme", "monorepo", "devbox", "fulldna"])
        agents.voiceAgents = []
        XCTAssertEqual(tools.roster(), "There are no agents right now.")
        XCTAssertEqual(tools.vocabulary(), ["crew"])
        XCTAssertEqual(VoiceTools.readback("auneme", "Allow Edit(src/a.cpp)?"), "auneme wants to edit src/a.cpp")
        XCTAssertEqual(VoiceTools.readback("auneme", "Overwrite src/a.cpp?"), "auneme wants to Overwrite src/a.cpp?")
    }

    func testNamesThatDontMatch() {
        XCTAssertEqual(run("read", ["agent": "kubernetes"])["error"], "no agent called kubernetes")
        XCTAssertEqual(run("read", ["agent": "monorepo"]),
                       ["error": "which one?", "candidates": ["monorepo on omarchy", "monorepo on devbox"]])
        XCTAssertEqual(run("focus", ["agent": "the monorepo agent on devbox"]), ["ok": true])
        XCTAssertEqual(agents.focused, ["d/1"])
    }

    func testRead() {
        agents.screens["o/1"] = ["first", "", "  second  ", "   ", "third"] + Array(repeating: "", count: 5)
        XCTAssertEqual(run("read", ["agent": "crew"]), ["name": "crew", "state": "working", "screen": "first\n  second\nthird"])
        XCTAssertEqual(run("read", ["agent": "crew", "lines": 2])["screen"], "  second\nthird")
        XCTAssertEqual(run("read", ["agent": "full DNA"]), ["name": "fulldna", "state": "not started", "screen": ""])
        XCTAssertEqual(run("read", ["agent": "auneme"])["error"], "couldn't read auneme's screen")
        agents.focusedAgent = "o/1"
        XCTAssertEqual(run("read", ["agent": "it"])["name"], "crew")
    }

    func testSayAsksBeforeDestructive() {
        XCTAssertEqual(run("say", ["agent": "crew", "text": "run the tests and fix whatever fails"]), ["ok": true])
        XCTAssertEqual(agents.typed.last?.0, "o/1")
        XCTAssertEqual(agents.typed.last?.1, "run the tests and fix whatever fails")

        let refused = run("say", ["agent": "auneme", "text": "git push --force origin main"])
        XCTAssertEqual(refused, ["needs_confirmation": true, "readback": "Tell auneme: git push --force origin main"])
        XCTAssertEqual(agents.typed.count, 1)
        XCTAssertEqual(run("say", ["agent": "auneme", "text": "git push --force origin main", "confirmed": true]), ["ok": true])
        XCTAssertEqual(agents.typed.count, 2)

        XCTAssertEqual(run("say", ["agent": "fulldna", "text": "hi"])["error"], "fulldna isn't running")
    }

    func testAnswer() {
        XCTAssertEqual(run("answer", ["choice": "yes"]), ["error": "nothing is waiting for an answer"])
        _ = tools.update()
        agents.set("o/2", .needsYou, question: "Allow Bash(cargo test)?")
        _ = tools.update()
        XCTAssertEqual(tools.lastAsked, "o/2")
        agents.screens["o/2"] = ["Allow Bash(cargo test)?", "❯ 1. Yes", "  2. No"]
        XCTAssertNotNil(run("answer", ["choice": "yes"])["error"].string)
        XCTAssertNotNil(run("answer", ["request": "stale", "choice": "yes"])["error"].string)
        XCTAssertTrue(agents.pressed.isEmpty)
        XCTAssertEqual(run("answer", ["request": "pending-o/2", "choice": "yes"]), ["ok": true])
        XCTAssertEqual(agents.pressed.last?.1, .characters("yes"))
        XCTAssertNotNil(run("answer", ["request": "pending-o/2", "choice": "enter"])["error"].string)
        // Named, but not waiting.
        XCTAssertEqual(run("answer", ["agent": "crew", "choice": "yes"]), ["error": "nothing is waiting for an answer"])
    }

    func testAnswerAsksBeforeDestructive() {
        _ = tools.update()
        agents.set("o/2", .needsYou, question: "Allow Bash(rm -rf build)?")
        _ = tools.update()
        agents.screens["o/2"] = ["Allow Bash(rm -rf build)?", "❯ 1. Yes", "  2. No"]
        let pressedBefore = agents.pressed.count
        XCTAssertEqual(run("answer", ["request": "pending-o/2", "choice": "yes"]),
                       ["needs_confirmation": true, "readback": "auneme wants to run rm -rf build"])
        XCTAssertEqual(run("answer", ["request": "pending-o/2", "choice": "no"]), ["ok": true], "saying no needs no read-back")
        XCTAssertEqual(run("answer", ["request": "pending-o/2", "choice": "yes", "confirmed": true]), ["ok": true])
        XCTAssertEqual(agents.pressed.count, pressedBefore + 2)

        // The question doesn't say it, but the screen does (Claude Code's hooks).
        agents.set("o/3", .needsYou)
        agents.screens["o/3"] = ["Bash command", "  git reset --hard origin/main", "Do you want to proceed?", "❯ 1. Yes"]
        XCTAssertEqual(run("answer", ["agent": "monorepo on omarchy", "request": "pending-o/3", "choice": "1"])["needs_confirmation"], true)
    }

    func testFocus() {
        XCTAssertEqual(run("focus", ["agent": "monorepo@devbox"]), ["ok": true])
        XCTAssertEqual(agents.focused, ["d/1"])
        XCTAssertEqual(run("say", ["agent": "it", "text": "carry on"]), ["ok": true])
        XCTAssertEqual(agents.typed.last?.0, "d/1")
    }

    func testCloseAsksFirst() {
        XCTAssertEqual(run("close", ["agent": "auneme"])["needs_confirmation"], true)
        XCTAssertEqual(agents.closed, [])
        XCTAssertEqual(run("close", ["agent": "auneme", "confirmed": true]), ["ok": true])
        XCTAssertEqual(agents.closed, ["o/2"])
    }

    func testCreateResolvesComputerFolderAndChecksSafety() {
        agents.voiceComputers = [
            VoiceComputer(id: "c-omarchy", name: "omarchy", connected: true, recent: ["~/Work/crew", "~/Work/auneme"]),
            VoiceComputer(id: "c-devbox", name: "devbox", connected: true, recent: ["~/Projects/FullDNA"]),
            VoiceComputer(id: "c-mini", name: "mini", connected: false, recent: []),
        ]
        agents.focusedAgent = "o/1"
        XCTAssertEqual(run("list_agents")["computers"].array.count, 3)

        // Defaults to focused agent's computer and matches bare folder name from recent.
        let r1 = run("create", ["agent": "Claude Code", "folder": "auneme", "name": "web"])
        XCTAssertEqual(r1["ok"], true)
        XCTAssertEqual(r1["name"], "web")
        XCTAssertEqual(r1["folder"], "~/Work/auneme")
        XCTAssertEqual(r1["computer"], "omarchy")
        XCTAssertEqual(agents.created.last?.computerId, "c-omarchy")
        XCTAssertEqual(agents.created.last?.agent, "claude")
        XCTAssertEqual(agents.created.last?.folder, "~/Work/auneme")
        XCTAssertEqual(agents.created.last?.name, "web")
        XCTAssertEqual(agents.created.last?.skip, false)

        // Explicit computer + bare folder resolved from recent.
        let r2 = run("create", ["agent": "codex", "folder": "FullDNA", "computer": "devbox"])
        XCTAssertEqual(r2["ok"], true)
        XCTAssertEqual(agents.created.last?.computerId, "c-devbox")
        XCTAssertEqual(agents.created.last?.folder, "~/Projects/FullDNA")

        // Offline computer rejected.
        XCTAssertEqual(run("create", ["agent": "claude", "computer": "mini"])["error"], "mini can't be reached right now")

        // skip_permissions requires confirmation.
        let countBefore = agents.created.count
        XCTAssertEqual(run("create", ["agent": "agy", "computer": "devbox", "skip_permissions": true])["needs_confirmation"], true)
        XCTAssertEqual(agents.created.count, countBefore)
        let r3 = run("create", ["agent": "agy", "computer": "devbox", "skip_permissions": true, "confirmed": true])
        XCTAssertEqual(r3["ok"], true)
        XCTAssertEqual(agents.created.last?.skip, true)
    }

    func testConfigToolGetsAndSetsDesktopAndIOS() {
        let initial = run("config", ["action": "get", "target": "ios", "key": "display.fontSize"])
        XCTAssertEqual(initial["ok"], true)
        XCTAssertEqual(initial["value"].int, 13)

        let updated = run("config", ["action": "set", "target": "ios", "key": "voice.voice", "value": "Kore"])
        XCTAssertEqual(updated["ok"], true)
        XCTAssertEqual(agents.iosConfig["voice"]["voice"], "Kore")

        let bad = run("config", ["action": "set", "target": "desktop", "key": "display.fontSize", "value": "99"])
        XCTAssertNotNil(bad["error"].string)
    }

    func testAnnouncements() {
        XCTAssertEqual(tools.update(), [], "the first look only learns")
        agents.set("o/2", .needsYou, question: "Allow Bash(rm -rf build)?")
        agents.set("o/1", .done)
        let announced = tools.update()
        XCTAssertEqual(announced.map(\.text), ["crew is done", "auneme needs you: Allow Bash(rm -rf build)?"])
        XCTAssertEqual(tools.update(), [], "nothing new")

        var queue = AnnouncementQueue()
        announced.forEach { queue.add($0) }
        XCTAssertEqual(queue.take(stillTrue: tools.stillTrue),
                       "[crew] auneme needs you: Allow Bash(rm -rf build)?\n[crew] crew is done")

        // Their own instruction just caused it: no announcement.
        agents.set("o/1", .working)
        _ = tools.update()
        XCTAssertEqual(run("answer", ["agent": "auneme", "request": "pending-o/2", "choice": "no"]), ["ok": true])
        agents.set("o/2", .working)
        _ = tools.update()
        clock.time += 1
        agents.set("o/2", .needsYou, question: "Allow Bash(ls)?")
        XCTAssertEqual(tools.update(), [])
        clock.time += 5
        agents.set("o/1", .done)
        XCTAssertEqual(tools.update().map(\.text), ["crew is done"])

        // Names shared across computers get the computer.
        agents.set("d/1", .working)
        _ = tools.update()
        agents.set("d/1", .needsYou)
        XCTAssertEqual(tools.update().map(\.text), ["monorepo on devbox needs you"])
    }

    func testQueueCollapsesAndDropsStale() {
        var queue = AnnouncementQueue()
        queue.add(Announcement(id: "o/1", reason: .done, text: "crew is done."))
        queue.add(Announcement(id: "o/1", reason: .needsYou, text: "crew needs you."))
        XCTAssertEqual(queue.items.count, 1)
        agents.set("o/1", .working)
        XCTAssertNil(queue.take(stillTrue: tools.stillTrue))
    }
}

// MARK: The session, against a fake server

final class VoiceSessionTests: XCTestCase {
    private var agents: FakeAgents!
    private var clock: Clock!
    private var sockets: [FakeSocket] = []
    private var session: VoiceSession!
    private var played: [Data] = []
    private var interruptions = 0
    private var states: [VoiceState] = []

    private var socket: FakeSocket { sockets.last! }
    private let configuration = VoiceSession.Configuration(apiKey: "k", voice: "Puck", prompt: "You are Crew's voice supervisor.")

    override func setUp() {
        agents = FakeAgents.standard()
        clock = Clock()
        sockets = []
        let tools = VoiceTools(source: agents, now: { [unowned self] in self.clock.time })
        session = VoiceSession(tools: tools, queue: nil, now: { [unowned self] in self.clock.time },
                               after: { [unowned self] delay, block in self.clock.scheduled.append((self.clock.time + delay, block)) },
                               makeSocket: { [unowned self] key in
                                   XCTAssertEqual(key, "k")
                                   let socket = FakeSocket()
                                   self.sockets.append(socket)
                                   return socket
                               })
        session.onAudio = { [unowned self] in self.played.append($0) }
        session.onInterrupted = { [unowned self] in self.interruptions += 1 }
        session.onState = { [unowned self] in self.states.append($0) }
    }

    func testNoKey() {
        session.start(.init(apiKey: " ", voice: "", prompt: ""))
        XCTAssertEqual(session.state, .error("Add your Gemini API key in Settings."))
        XCTAssertTrue(sockets.isEmpty)
    }

    func testTheConversationGoesToTheStreamAndComesBack() throws {
        // Finished lines go to the Supervisor's stream; the stream's lines,
        // from any device, become the conversation, with what's still being
        // said here at the end.
        var finished: [VoiceLine] = []
        session.onLine = { finished.append($0) }
        session.start(configuration)
        socket.server(#"{"setupComplete": {}}"#)
        session.sendText("status?")
        XCTAssertEqual(finished.map(\.kind), ["you"])
        XCTAssertEqual(finished.last?.text, "status?")
        socket.server(#"{"serverContent": {"outputTranscription": {"text": "All quiet."}}}"#)
        XCTAssertEqual(finished.count, 1)
        socket.server(#"{"serverContent": {"turnComplete": true}}"#)
        XCTAssertEqual(finished.map(\.kind), ["you", "crew"])
        XCTAssertEqual(finished.last?.text, "All quiet.")

        socket.server(#"{"serverContent": {"outputTranscription": {"text": "One more"}}}"#)
        session.adoptTranscript([
            ["key": "a", "kind": "you", "text": "from the laptop", "at": 1],
            ["key": "b", "kind": "crew", "text": "Hello, laptop.", "at": 2],
            ["key": "e", "kind": "event", "event": "finished", "at": 3],
        ])
        XCTAssertEqual(session.transcript.map(\.text), ["from the laptop", "Hello, laptop.", "One more"])
        XCTAssertEqual(session.transcript.map(\.key), ["a", "b", nil])
        let ids = session.transcript.prefix(2).map(\.id)
        session.adoptTranscript([
            ["key": "a", "kind": "you", "text": "from the laptop", "at": 1],
            ["key": "b", "kind": "crew", "text": "Hello, laptop.", "at": 2],
        ])
        XCTAssertEqual(session.transcript.prefix(2).map(\.id), ids)
    }

    func testTheWholeLoop() throws {
        session.start(configuration)
        XCTAssertEqual(session.state, .connecting)
        let setup = socket.sent[0]["setup"]
        XCTAssertTrue(setup["systemInstruction"]["parts"][0]["text"].string!
            .hasPrefix("You are Crew's voice supervisor.\n\nAgents right now: crew (Claude Code"))
        XCTAssertEqual(setup["sessionResumption"], [:])
        XCTAssertTrue(setup["inputAudioTranscription"]["customVocabulary"].array.contains("auneme"))

        // No audio before setupComplete.
        session.sendAudio(Data([1, 2]))
        XCTAssertEqual(socket.sent.count, 1)
        socket.server(#"{"setupComplete": {}}"#)
        XCTAssertEqual(session.state, .listening)
        session.sendAudio(Data([1, 2]))
        XCTAssertEqual(socket.sent.last, GeminiLive.audio(Data([1, 2])))

        // The person asks; the model calls a tool.
        socket.server(#"{"serverContent": {"inputTranscription": {"text": "What's everyone"}}}"#)
        socket.server(#"{"serverContent": {"inputTranscription": {"text": " doing?"}}}"#)
        socket.server(#"{"sessionResumptionUpdate": {"newHandle": "h1", "resumable": true}}"#)
        socket.server(#"{"toolCall": {"functionCalls": [{"name": "list_agents", "args": {}, "id": "call_1"}]}}"#)
        let response = socket.sent("toolResponse").last!["toolResponse"]["functionResponses"][0]
        XCTAssertEqual(response["id"], "call_1")
        XCTAssertEqual(response["name"], "list_agents")
        XCTAssertEqual(response["scheduling"], "WHEN_IDLE")
        XCTAssertEqual(response["response"]["agents"].array.count, 5)
        XCTAssertEqual(session.state, .thinking, "waiting for the reply")
        // The turn that held the call ends before the reply comes.
        socket.server(#"{"serverContent": {"generationComplete": true}}"#)
        socket.server(#"{"serverContent": {"turnComplete": true}}"#)
        XCTAssertEqual(session.state, .thinking)

        // The reply: audio, played in order.
        socket.server(#"{"serverContent": {"modelTurn": {"parts": [{"inlineData": {"mimeType": "audio/pcm;rate=24000", "data": "AAEC"}}]}, "outputTranscription": {"text": "Crew is "}}}"#)
        socket.server(#"{"serverContent": {"modelTurn": {"parts": [{"inlineData": {"mimeType": "audio/pcm;rate=24000", "data": "AwQ="}}]}, "outputTranscription": {"text": "working."}}}"#)
        XCTAssertEqual(played, [Data([0, 1, 2]), Data([3, 4])])
        session.playbackChanged(playing: true)
        XCTAssertEqual(session.state, .speaking)

        // The person talks over it.
        socket.server(#"{"serverContent": {"interrupted": true}}"#)
        XCTAssertEqual(interruptions, 1)
        session.playbackChanged(playing: false)
        XCTAssertEqual(session.state, .listening)

        XCTAssertEqual(session.transcript.map(\.role), [.you, .action, .supervisor])
        XCTAssertEqual(session.transcript.map(\.text), ["What's everyone doing?", "Looked at the agents", "Crew is working."])

        // goAway: a new connection, resuming.
        let first = socket
        socket.server(#"{"goAway": {"timeLeft": "5s"}}"#)
        XCTAssertTrue(first.closed)
        XCTAssertEqual(sockets.count, 2)
        XCTAssertEqual(socket.sent[0]["setup"]["sessionResumption"], ["handle": "h1"])
        XCTAssertEqual(session.state, .connecting)
        first.server(#"{"setupComplete": {}}"#)
        XCTAssertEqual(session.state, .connecting, "the old connection no longer counts")
        socket.server(#"{"setupComplete": {}}"#)
        XCTAssertEqual(session.state, .listening)

        // An unexpected close: back off 1 s, and resume.
        socket.serverCloses(1011, "Internal error")
        XCTAssertEqual(sockets.count, 2)
        clock.advance(0.9)
        XCTAssertEqual(sockets.count, 2)
        clock.advance(0.2)
        XCTAssertEqual(sockets.count, 3)
        XCTAssertEqual(socket.sent[0]["setup"]["sessionResumption"], ["handle": "h1"])
        // A close with no reason: back off 2 s, still resuming.
        socket.serverCloses(nil, nil)
        clock.advance(1.5)
        XCTAssertEqual(sockets.count, 3)
        clock.advance(1)
        XCTAssertEqual(sockets.count, 4)
        XCTAssertEqual(socket.sent[0]["setup"]["sessionResumption"], ["handle": "h1"])
        // It won't resume (1008 before setup): once more, afresh, at once.
        socket.serverCloses(1008, "Session handle expired")
        XCTAssertEqual(sockets.count, 5)
        XCTAssertEqual(socket.sent[0]["setup"]["sessionResumption"], [:])
        socket.server(#"{"setupComplete": {}}"#)
        XCTAssertEqual(session.state, .listening)
        // 1008 once set up is just a lost connection.
        socket.serverCloses(1008, "Policy")
        clock.advance(1.1)
        XCTAssertEqual(sockets.count, 6)

        // A bad key is final.
        socket.serverCloses(1008, "API key not valid. Please pass a valid API key.")
        XCTAssertEqual(session.state, .error("Gemini didn't accept the API key. Check it in Settings."))
        clock.advance(60)
        XCTAssertEqual(sockets.count, 6)
        XCTAssertFalse(session.isOn)
    }

    func testDeclarationsFromTheBundledSpec() {
        session.start(.init(apiKey: "k", voice: "", prompt: "p", declarations: [["name": "only"]]))
        XCTAssertEqual(socket.sent[0]["setup"]["tools"][0]["functionDeclarations"], [["name": "only"]])
    }

    func testCancelledCallsGetNoResponse() {
        final class Slow: FakeAgents {
            var pending: (([String]?) -> Void)?
            override func readScreen(_ id: String, completion: @escaping ([String]?) -> Void) { pending = completion }
        }
        let slow = Slow()
        slow.voiceAgents = FakeAgents.standard().voiceAgents
        session.tools.source = slow
        session.start(configuration)
        socket.server(#"{"setupComplete": {}}"#)
        socket.server(#"{"toolCall": {"functionCalls": [{"name": "read", "args": {"agent": "crew"}, "id": "c1"}]}}"#)
        XCTAssertEqual(session.state, .thinking)
        socket.server(#"{"toolCallCancellation": {"ids": ["c1"]}}"#)
        slow.pending?(["x"])
        XCTAssertTrue(socket.sent("toolResponse").isEmpty)
        XCTAssertEqual(session.state, .listening)
    }

    func testMuteAndPause() {
        session.start(configuration)
        socket.server(#"{"setupComplete": {}}"#)
        session.setMuted(true)
        XCTAssertEqual(socket.sent.last, GeminiLive.audioStreamEnd)
        let count = socket.sent.count
        session.sendAudio(Data([1]))
        XCTAssertEqual(socket.sent.count, count, "muted: nothing goes")
        session.setMuted(false)
        session.sendAudio(Data([1]))
        XCTAssertEqual(socket.sent.count, count + 1)
        session.setPaused(true)
        XCTAssertEqual(socket.sent.last, GeminiLive.audioStreamEnd)
        XCTAssertEqual(interruptions, 1, "playback stops for the call")
        session.sendAudio(Data([1]))
        XCTAssertEqual(socket.sent.count, count + 2)
    }

    func testAnnouncementsWaitForQuiet() {
        session.start(configuration)
        socket.server(#"{"setupComplete": {}}"#)
        socket.server(#"{"serverContent": {"inputTranscription": {"text": "hello"}}}"#)
        agents.set("o/1", .done)
        agents.set("o/2", .needsYou, question: "Allow Bash(rm -rf build)?")
        session.agentsChanged()
        XCTAssertTrue(socket.sent("clientContent").isEmpty, "the person just spoke")
        clock.advance(1)
        session.tick()
        XCTAssertTrue(socket.sent("clientContent").isEmpty)
        // The supervisor is speaking.
        session.playbackChanged(playing: true)
        clock.advance(1)
        session.tick()
        XCTAssertTrue(socket.sent("clientContent").isEmpty)
        session.playbackChanged(playing: false)
        session.tick()
        XCTAssertTrue(socket.sent("clientContent").isEmpty, "the supervisor only just stopped")
        clock.advance(0.6)
        session.tick()
        let sent = socket.sent("clientContent")
        XCTAssertEqual(sent, [GeminiLive.text("""
            [crew] auneme needs you: Allow Bash(rm -rf build)?
            [crew] crew is done
            [crew] Pending request for auneme: {"id":"pending-o/2"}
            """)])
        XCTAssertEqual(session.state, .thinking)
        XCTAssertEqual(session.pendingAnnouncements, 0)
        // No reply ever comes: stop showing thinking.
        clock.advance(VoiceSession.replyTimeout + 1)
        session.tick()
        XCTAssertEqual(session.state, .listening)
    }

    func testTypedMessagesQueueExpandMentionsAndStaySilentWhenVoiceIsOff() {
        session.start(configuration, voiceOn: false)
        XCTAssertFalse(session.voiceOn)
        // Typed while connecting: queued in outbox and shown in transcript immediately.
        session.sendText("check @crew and @auneme, email me at mike@hudack.com")
        XCTAssertEqual(session.transcript.last?.role, .you)
        XCTAssertEqual(session.transcript.last?.text, "check @crew and @auneme, email me at mike@hudack.com")
        XCTAssertTrue(socket.sent("clientContent").isEmpty)

        // Setup completes: outbox flushes with expanded @mentions, ignoring email addresses.
        socket.server(#"{"setupComplete": {}}"#)
        let sent = socket.sent("clientContent")
        XCTAssertEqual(sent.count, 1)
        let payload = sent[0]["clientContent"]["turns"][0]["parts"][0]["text"].string ?? ""
        XCTAssertTrue(payload.hasPrefix("check @crew and @auneme, email me at mike@hudack.com\n\n"))
        XCTAssertTrue(payload.contains("[crew] @crew is the agent crew (Claude Code, ~/Work/crew, on omarchy)."))
        XCTAssertTrue(payload.contains("[crew] @auneme is the agent auneme (Codex, ~/Work/auneme, on omarchy)."))
        XCTAssertFalse(payload.contains("hudack.com is the agent"))
        XCTAssertEqual(session.state, .thinking)

        // Reply audio is NOT played while voiceOn == false, while text transcription appears.
        socket.server(#"{"serverContent": {"modelTurn": {"parts": [{"inlineData": {"mimeType": "audio/pcm;rate=24000", "data": "AQID"}}]}, "outputTranscription": {"text": "Both are running."}}}"#)
        XCTAssertTrue(played.isEmpty)
        XCTAssertEqual(session.transcript.last?.role, .supervisor)
        XCTAssertEqual(session.transcript.last?.text, "Both are running.")

        // Turning voice on lets audio play and mic audio send; turning it off stops playback cleanly.
        session.setVoiceOn(true)
        socket.server(#"{"serverContent": {"modelTurn": {"parts": [{"inlineData": {"mimeType": "audio/pcm;rate=24000", "data": "AQID"}}]}}}"#)
        XCTAssertEqual(played, [Data([1, 2, 3])])
        session.playbackChanged(playing: true)
        session.setVoiceOn(false)
        XCTAssertEqual(interruptions, 1)
        XCTAssertEqual(socket.sent.last, GeminiLive.audioStreamEnd)
    }

    func testWithMentionsMatchesLongestNameAndFuzzyWord() {
        let list = [
            VoiceAgent(id: "1", name: "Crew", agent: "Claude Code", folder: "~/Work/crew", computer: "mac", state: .idle),
            VoiceAgent(id: "2", name: "Crew iOS", agent: "Codex", folder: "~/Work/crew/ios", computer: "mac", state: .working),
            VoiceAgent(id: "3", name: "FullDNA", agent: "Claude Code", folder: "~/Projects/FullDNA", computer: "hetzner", state: .idle),
        ]
        let out = VoiceSession.withMentions("tell @Crew iOS to test and check @fulldna.", agents: list)
        XCTAssertTrue(out.contains("[crew] @Crew iOS is the agent Crew iOS (Codex, ~/Work/crew/ios, on mac)."))
        XCTAssertTrue(out.contains("[crew] @fulldna is the agent FullDNA (Claude Code, ~/Projects/FullDNA, on hetzner)."))
        XCTAssertFalse(out.contains("is the agent Crew ("))
    }

    func testSupervisorSeesRenderedScreen() {
        agents.screens["o/1"] = ["build started", "compiling main.swift"]
        agents.screens["o/2"] = ["tests: 8 passed", "ready>"]
        agents.focusedAgent = "o/1"
        session.start(configuration, voiceOn: false)
        socket.server(#"{"setupComplete": {}}"#)

        // Initial focused screen is pushed silently (turnComplete: false) after 0.3 s.
        session.tick()
        XCTAssertTrue(socket.sent("clientContent").isEmpty)
        clock.advance(0.4)
        session.tick()
        let initial = socket.sent("clientContent")
        XCTAssertEqual(initial.count, 1)
        XCTAssertEqual(initial[0]["clientContent"]["turnComplete"], false)
        XCTAssertEqual(initial[0]["clientContent"]["turns"][0]["parts"][0]["text"],
                       "[crew] Screen update for crew (on omarchy):\nbuild started\ncompiling main.swift")

        // Typed turn when screen is unchanged doesn't duplicate it.
        session.sendText("status?")
        XCTAssertEqual(socket.sent("clientContent").count, 2)
        XCTAssertEqual(socket.sent("clientContent").last?["clientContent"]["turns"][0]["parts"][0]["text"], "status?")
        socket.server(#"{"serverContent": {"outputTranscription": {"text": "Compiling."}, "turnComplete": true}}"#)

        // Typed turn after focused screen changes attaches the new tail.
        agents.screens["o/1"] = ["build started", "error: missing brace"]
        session.sendText("what failed?")
        let typedText = socket.sent("clientContent").last?["clientContent"]["turns"][0]["parts"][0]["text"].string ?? ""
        XCTAssertTrue(typedText.contains("[crew] Current screen of crew (on omarchy):\nbuild started\nerror: missing brace"))
        socket.server(#"{"serverContent": {"outputTranscription": {"text": "Missing brace."}, "turnComplete": true}}"#)

        // Mentioning another agent attaches that agent's screen tail.
        session.sendText("check @auneme")
        let mentionText = socket.sent("clientContent").last?["clientContent"]["turns"][0]["parts"][0]["text"].string ?? ""
        XCTAssertTrue(mentionText.contains("[crew] @auneme is the agent auneme"))
        XCTAssertTrue(mentionText.contains("[crew] Current screen of auneme (on omarchy):\ntests: 8 passed\nready>"))
        socket.server(#"{"serverContent": {"outputTranscription": {"text": "8 tests passed."}, "turnComplete": true}}"#)

        // Terminal output settling on focused agent pushes silent screen update after 2.5 s.
        let beforeSilent = socket.sent("clientContent").count
        agents.screens["o/1"] = ["error fixed", "build succeeded"]
        session.screenChanged("o/1")
        clock.advance(1.0)
        session.tick()
        XCTAssertEqual(socket.sent("clientContent").count, beforeSilent, "still settling")
        clock.advance(2.0)
        session.tick()
        XCTAssertEqual(socket.sent("clientContent").count, beforeSilent + 1)
        let settled = socket.sent("clientContent").last!["clientContent"]
        XCTAssertEqual(settled["turnComplete"], false)
        XCTAssertTrue(settled["turns"][0]["parts"][0]["text"].string?.contains("build succeeded") == true)

        // Identical screen doesn't send a duplicate update.
        session.screenChanged("o/1")
        clock.advance(3.0)
        session.tick()
        XCTAssertEqual(socket.sent("clientContent").count, beforeSilent + 1)

        // Switching focus pushes the newly focused agent's screen when changed.
        agents.screens["o/2"] = ["tests: 9 passed", "done!"]
        agents.focusedAgent = "o/2"
        session.focusChanged()
        clock.advance(0.4)
        session.tick()
        let focusedPush = socket.sent("clientContent").last!["clientContent"]
        XCTAssertEqual(focusedPush["turnComplete"], false)
        XCTAssertTrue(focusedPush["turns"][0]["parts"][0]["text"].string?.contains("Screen update for auneme (on omarchy):\ntests: 9 passed\ndone!") == true)

        // Announcements attach the primary agent's screen tail while keeping transcript notice clean.
        agents.screens["o/2"] = ["Allow Bash(git push)?", "1. Allow  2. Deny"]
        agents.set("o/2", .needsYou, question: "Allow Bash(git push)?")
        session.agentsChanged()
        clock.advance(VoiceSession.quietBeforeAnnouncing + 0.1)
        session.tick()
        let announced = socket.sent("clientContent").last!["clientContent"]
        XCTAssertEqual(announced["turnComplete"], true)
        let announcedText = announced["turns"][0]["parts"][0]["text"].string ?? ""
        XCTAssertTrue(announcedText.contains("[crew] auneme needs you: Allow Bash(git push)?"))
        XCTAssertTrue(announcedText.contains("[crew] Current screen of auneme (on omarchy):\nAllow Bash(git push)?\n1. Allow  2. Deny"))
        XCTAssertEqual(session.transcript.last?.role, .notice)
        XCTAssertEqual(session.transcript.last?.text, "auneme needs you: Allow Bash(git push)?")
    }

    func testFastTypedStreamWithToolsAndScreenTimeout() {
        final class FakeTextClient: VoiceTextClient {
            struct Req {
                let apiKey: String
                let body: JSON
                let onEvent: (JSON) -> Void
                let onComplete: (Result<Void, Error>) -> Void
            }
            var requests: [Req] = []
            var cancelled = 0

            func stream(apiKey: String, body: JSON,
                        onEvent: @escaping (JSON) -> Void,
                        onComplete: @escaping (Result<Void, Error>) -> Void) -> () -> Void {
                requests.append(Req(apiKey: apiKey, body: body, onEvent: onEvent, onComplete: onComplete))
                return { [weak self] in self?.cancelled += 1 }
            }
        }
        final class SlowScreenAgents: FakeAgents {
            var hangScreen = false
            override func readScreen(_ id: String, completion: @escaping ([String]?) -> Void) {
                if hangScreen { return }
                super.readScreen(id, completion: completion)
            }
        }

        let slowAgents = SlowScreenAgents()
        slowAgents.voiceAgents = FakeAgents.standard().voiceAgents
        slowAgents.voiceAgents[0].screenTail = "tests: 63 passed"
        slowAgents.focusedAgent = "o/1"
        let textClient = FakeTextClient()
        let tools = VoiceTools(source: slowAgents, now: { [unowned self] in self.clock.time })
        var fastSockets: [FakeSocket] = []
        let fastSession = VoiceSession(
            tools: tools,
            queue: nil,
            now: { [unowned self] in self.clock.time },
            after: { [unowned self] delay, block in self.clock.scheduled.append((self.clock.time + delay, block)) },
            textClient: textClient,
            makeSocket: { _ in
                let s = FakeSocket()
                fastSockets.append(s)
                return s
            }
        )

        fastSession.start(configuration, voiceOn: false)
        XCTAssertTrue(fastSockets.isEmpty, "typed mode should not open a Live WebSocket")
        XCTAssertEqual(fastSession.state, .off)

        // Slow screen read times out at 150ms and dispatches without hanging.
        slowAgents.hangScreen = true
        fastSession.sendText("What's everyone doing?")
        XCTAssertTrue(textClient.requests.isEmpty)
        clock.advance(0.2)
        XCTAssertEqual(textClient.requests.count, 1)
        XCTAssertEqual(fastSession.state, .thinking)
        let firstReq = textClient.requests[0]
        XCTAssertEqual(firstReq.apiKey, "k")
        XCTAssertEqual(firstReq.body["generationConfig"]["thinkingConfig"]["thinkingLevel"], "MINIMAL")
        for decl in firstReq.body["tools"][0]["functionDeclarations"].array {
            XCTAssertTrue(decl["behavior"].isNull)
        }

        // Model returns a functionCall with thoughtSignature -> tool runs and next request preserves it.
        firstReq.onEvent(["candidates": [["content": ["parts": [[
            "functionCall": ["id": "fc1", "name": "list_agents", "args": [:]],
            "thoughtSignature": "sig-abc",
        ]]]]]])
        firstReq.onComplete(.success(()))

        XCTAssertEqual(textClient.requests.count, 2)
        let secondContents = textClient.requests[1].body["contents"].array
        XCTAssertEqual(secondContents.count, 3)
        XCTAssertEqual(secondContents[1]["parts"][0]["thoughtSignature"], "sig-abc")
        let toolResp = secondContents[2]["parts"][0]["functionResponse"]
        XCTAssertEqual(toolResp["name"], "list_agents")
        XCTAssertEqual(toolResp["response"]["agents"][0]["screen_tail"], "tests: 63 passed")

        // Model streams text chunks -> transcript updates incrementally and returns to .off.
        textClient.requests[1].onEvent(["candidates": [["content": ["parts": [["text": "Crew is "]]]]]])
        textClient.requests[1].onEvent(["candidates": [["content": ["parts": [["text": "passing tests."]]]]]])
        textClient.requests[1].onComplete(.success(()))
        XCTAssertEqual(fastSession.state, .off)
        XCTAssertEqual(fastSession.transcript.last?.role, .supervisor)
        XCTAssertEqual(fastSession.transcript.last?.text, "Crew is passing tests.")
        XCTAssertTrue(fastSockets.isEmpty)
    }

    func testSilentScreenUpdateRespectsCooldown() {
        agents.screens["o/1"] = ["line 1"]
        agents.focusedAgent = "o/1"
        session.start(configuration, voiceOn: false)
        socket.server(#"{"setupComplete": {}}"#)
        clock.advance(0.4)
        session.tick()
        let countAfterFirst = socket.sent("clientContent").count
        XCTAssertEqual(countAfterFirst, 1)

        // Another screen change 3s later is held by the 10s same-agent cooldown.
        agents.screens["o/1"] = ["line 2"]
        session.screenChanged("o/1")
        clock.advance(3.0)
        session.tick()
        XCTAssertEqual(socket.sent("clientContent").count, countAfterFirst)

        // After cooldown elapses, the next update can go through.
        clock.advance(8.0)
        session.tick()
        XCTAssertEqual(socket.sent("clientContent").count, countAfterFirst + 1)
    }

    func testTypedAndVoiceModesSurfaceWaitingAgents() {
        final class FakeTextClient: VoiceTextClient {
            struct Req {
                let body: JSON
                let onEvent: (JSON) -> Void
                let onComplete: (Result<Void, Error>) -> Void
            }
            var requests: [Req] = []
            func stream(apiKey: String, body: JSON,
                        onEvent: @escaping (JSON) -> Void,
                        onComplete: @escaping (Result<Void, Error>) -> Void) -> () -> Void {
                requests.append(Req(body: body, onEvent: onEvent, onComplete: onComplete))
                return {}
            }
        }

        let localAgents = FakeAgents.standard()
        localAgents.screens["o/1"] = ["Committed 42123ff to master.", "100% tests passed."]
        localAgents.screens["o/2"] = ["Allow Bash(git status)?", "1. Yes", "2. No"]
        let textClient = FakeTextClient()
        let tools = VoiceTools(source: localAgents, now: { [unowned self] in self.clock.time })
        var liveSockets: [FakeSocket] = []
        let typed = VoiceSession(
            tools: tools,
            queue: nil,
            now: { [unowned self] in self.clock.time },
            after: { [unowned self] delay, block in self.clock.scheduled.append((self.clock.time + delay, block)) },
            textClient: textClient,
            makeSocket: { _ in
                let s = FakeSocket()
                liveSockets.append(s)
                return s
            }
        )

        typed.start(configuration, voiceOn: false)
        typed.setPanelOpen(true)

        // Transition to needsYou while voice is off posts notice AND fires fast text summary.
        localAgents.set("o/2", .needsYou, question: "permission to go on")
        typed.agentsChanged()
        XCTAssertEqual(textClient.requests.count, 1)
        XCTAssertTrue(liveSockets.isEmpty)
        let reqSys = textClient.requests[0].body["systemInstruction"]["parts"][0]["text"].string ?? ""
        XCTAssertTrue(reqSys.contains("live, authoritative snapshot"))
        let reqUser = textClient.requests[0].body["contents"][0]["parts"][0]["text"].string ?? ""
        XCTAssertTrue(reqUser.contains("[crew] auneme needs you: permission to go on"))
        XCTAssertTrue(reqUser.contains("Allow Bash(git status)?"))
        // If another agent finishes while a typed reply is streaming, it queues until the stream ends.
        localAgents.set("o/1", .done)
        typed.agentsChanged()
        XCTAssertEqual(textClient.requests.count, 1)

        textClient.requests[0].onEvent(["candidates": [["content": ["parts": [["text": "auneme wants to run git status."]]]]]])
        textClient.requests[0].onComplete(.success(()))

        // Queued done announcement now fires with its screen tail for a terse summary.
        XCTAssertEqual(textClient.requests.count, 2)
        let doneContents = textClient.requests[1].body["contents"].array
        let doneUser = doneContents.last?["parts"][0]["text"].string ?? ""
        XCTAssertTrue(doneUser.contains("[crew] crew is done"))
        XCTAssertTrue(doneUser.contains("Committed 42123ff to master."))
        textClient.requests[1].onEvent(["candidates": [["content": ["parts": [["text": "crew pushed 42123ff — all tests pass."]]]]]])
        textClient.requests[1].onComplete(.success(()))
        XCTAssertEqual(typed.transcript.last?.role, .supervisor)
        XCTAssertEqual(typed.transcript.last?.text, "crew pushed 42123ff — all tests pass.")

        // Turning voice on while auneme is ALREADY needsYou warns about initial roster and announces it.
        let voiceTools = VoiceTools(source: localAgents, now: { [unowned self] in self.clock.time })
        let liveSession = VoiceSession(
            tools: voiceTools,
            queue: nil,
            now: { [unowned self] in self.clock.time },
            after: { [unowned self] delay, block in self.clock.scheduled.append((self.clock.time + delay, block)) },
            textClient: textClient,
            makeSocket: { _ in
                let s = FakeSocket()
                liveSockets.append(s)
                return s
            }
        )
        liveSession.start(configuration, voiceOn: true)
        let liveSock = liveSockets.last!
        let liveSys = liveSock.sent[0]["setup"]["systemInstruction"]["parts"][0]["text"].string ?? ""
        XCTAssertTrue(liveSys.contains("only the initial snapshot"))
        liveSock.server(#"{"setupComplete": {}}"#)
        liveSession.tick()
        let announced = liveSock.sent("clientContent").last?["clientContent"]["turns"][0]["parts"][0]["text"].string ?? ""
        XCTAssertTrue(announced.contains("[crew] auneme needs you: permission to go on"))
    }

    func testThinVoiceBridgeUsesPureSTTAndStatelessTTS() {
        final class FakeTtsClient: VoiceTextClient {
            var bodies: [JSON] = []
            var cancelled = 0
            var onStream: ((JSON, @escaping (JSON) -> Void, @escaping (Result<Void, Error>) -> Void) -> Void)?
            func stream(apiKey: String, body: JSON,
                        onEvent: @escaping (JSON) -> Void,
                        onComplete: @escaping (Result<Void, Error>) -> Void) -> () -> Void {
                bodies.append(body)
                onStream?(body, onEvent, onComplete)
                return { self.cancelled += 1 }
            }
        }

        let tts = FakeTtsClient()
        let pcm = Data(repeating: 9, count: 400)
        tts.onStream = { _, onEvent, onComplete in
            onEvent(["candidates": [["content": ["parts": [[
                "inlineData": [
                    "mimeType": "audio/L16;codec=pcm;rate=24000",
                    "data": .string(pcm.base64EncodedString()),
                ],
            ]]]]]])
            onComplete(.success(()))
        }

        var localSockets: [FakeSocket] = []
        var scheduled: [(TimeInterval, () -> Void)] = []
        let bridged = VoiceSession(
            tools: VoiceTools(source: agents),
            queue: nil,
            now: { [unowned self] in self.clock.time },
            after: { delay, block in scheduled.append((delay, block)) },
            ttsClient: tts,
            makeSocket: { _ in
                let s = FakeSocket()
                localSockets.append(s)
                return s
            })

        var asked: [String] = []
        var postedLines: [VoiceLine] = []
        var playedAudio: [Data] = []
        bridged.onLine = { postedLines.append($0) }
        bridged.onAudio = { playedAudio.append($0) }
        bridged.useSupervisorBridge = { true }
        bridged.onAskSupervisor = { message, reply in
            asked.append(message)
            reply("API agent finished cleanly.")
        }

        bridged.start(configuration, voiceOn: true)
        let sock = localSockets.last!
        let setup = sock.sent[0]["setup"]
        XCTAssertTrue(setup["tools"].isNull)
        XCTAssertTrue(setup["outputAudioTranscription"].isNull)
        let vocab = setup["inputAudioTranscription"]["customVocabulary"].array.compactMap(\.string)
        XCTAssertTrue(vocab.contains("crew"))
        XCTAssertTrue(vocab.contains("auneme"))

        sock.server(#"{"setupComplete": {}}"#)
        // Multi-chunk raw inputTranscription passes verbatim to the CLI Supervisor.
        sock.server(#"{"serverContent": {"inputTranscription": {"text": "how is "}}}"#)
        sock.server(#"{"serverContent": {"inputTranscription": {"text": "api"}, "turnComplete": true}}"#)

        XCTAssertEqual(asked, ["how is api"])
        XCTAssertEqual(tts.bodies.count, 1)
        XCTAssertEqual(tts.bodies[0]["contents"][0]["parts"][0]["text"].string, "API agent finished cleanly.")
        XCTAssertEqual(tts.bodies[0]["generationConfig"]["responseModalities"][0].string, "AUDIO")
        XCTAssertEqual(tts.bodies[0]["generationConfig"]["speechConfig"]["voiceConfig"]["prebuiltVoiceConfig"]["voiceName"].string, "Puck")
        XCTAssertEqual(playedAudio, [pcm])
        XCTAssertTrue(postedLines.isEmpty)
        XCTAssertEqual(sock.sent("clientContent").count, 0)
        XCTAssertEqual(sock.sent("toolResponse").count, 0)
    }

    func testBridgedVoicePureIOSuppressesLiveAudioHandlesBargeInAndTypedMessages() {
        final class FakeTtsClient: VoiceTextClient {
            var bodies: [JSON] = []
            var cancelled = 0
            var warmUps = 0
            var pendingCompletes: [(onEvent: (JSON) -> Void, onComplete: (Result<Void, Error>) -> Void)] = []
            func warmUp() { warmUps += 1 }
            func stream(apiKey: String, body: JSON,
                        onEvent: @escaping (JSON) -> Void,
                        onComplete: @escaping (Result<Void, Error>) -> Void) -> () -> Void {
                bodies.append(body)
                pendingCompletes.append((onEvent, onComplete))
                return { self.cancelled += 1 }
            }
        }

        let tts = FakeTtsClient()
        var localSockets: [FakeSocket] = []
        var scheduled: [(TimeInterval, () -> Void)] = []
        var bridgeEnabled = true
        let bridged = VoiceSession(
            tools: VoiceTools(source: agents),
            queue: nil,
            now: { [unowned self] in self.clock.time },
            after: { delay, block in scheduled.append((delay, block)) },
            ttsClient: tts,
            makeSocket: { _ in
                let s = FakeSocket()
                localSockets.append(s)
                return s
            })

        var asked: [String] = []
        var pendingReplies: [(String) -> Void] = []
        var postedLines: [VoiceLine] = []
        var playedAudio: [Data] = []
        var interruptions = 0

        bridged.onLine = { postedLines.append($0) }
        bridged.onAudio = { playedAudio.append($0) }
        bridged.onInterrupted = { interruptions += 1 }
        bridged.useSupervisorBridge = { bridgeEnabled }
        bridged.onAskSupervisor = { message, reply in
            asked.append(message)
            pendingReplies.append(reply)
        }

        bridged.start(configuration, voiceOn: true)
        XCTAssertEqual(tts.warmUps, 1)
        let sock = localSockets.last!
        sock.server(#"{"setupComplete": {}}"#)
        let bogusLivePcm = Data(repeating: 7, count: 400).base64EncodedString()

        // 1. Gemini Live audio/outputTranscription is completely ignored; settle timer flushes verbatim transcription.
        sock.server(#"{"serverContent": {"inputTranscription": {"text": "what branch is auneme on"}}}"#)
        sock.server("{\"serverContent\": {\"modelTurn\": {\"parts\": [{\"inlineData\": {\"mimeType\": \"audio/pcm;rate=24000\", \"data\": \"\(bogusLivePcm)\"}}]}}}")
        sock.server(#"{"serverContent": {"outputTranscription": {"text": "It is on master."}}}"#)
        XCTAssertTrue(playedAudio.isEmpty)
        XCTAssertTrue(postedLines.isEmpty)
        XCTAssertTrue(asked.isEmpty)
        XCTAssertEqual(scheduled.count, 1)
        XCTAssertEqual(scheduled[0].0, VoiceSession.bridgedSettleFastDelay)
        scheduled.removeFirst().1()
        XCTAssertEqual(asked, ["what branch is auneme on"])
        XCTAssertGreaterThanOrEqual(tts.warmUps, 2)
        // Late turnComplete from discarded Live turn doesn't double-send.
        sock.server(#"{"serverContent": {"turnComplete": true}}"#)
        XCTAssertEqual(asked.count, 1)

        // 1b. Real Gemini Live silent-transcriber flow: ACTIVITY_START -> inputTranscription -> ACTIVITY_END
        //     with NO modelTurn and NO turnComplete flushes verbatim after fast settle delay, and ACTIVITY_START
        //     cancels a premature pause so multi-part speech stays together.
        sock.server(#"{"voiceActivity": {"type": "ACTIVITY_START"}}"#)
        sock.server(#"{"serverContent": {"inputTranscription": {"text": "check "}}}"#)
        sock.server(#"{"voiceActivity": {"type": "ACTIVITY_END"}}"#)
        let firstEnd = scheduled.removeFirst()
        XCTAssertEqual(firstEnd.0, VoiceSession.bridgedSettleFastDelay)
        let cancelledTimer = firstEnd.1
        sock.server(#"{"voiceActivity": {"type": "ACTIVITY_START"}}"#)
        cancelledTimer() // Stale timer from mid-sentence pause must NOT flush early.
        XCTAssertEqual(asked.count, 1)
        sock.server(#"{"serverContent": {"inputTranscription": {"text": "auneme"}}}"#)
        sock.server(#"{"voiceActivity": {"type": "ACTIVITY_END"}}"#)
        let secondEnd = scheduled.removeFirst()
        XCTAssertEqual(secondEnd.0, VoiceSession.bridgedSettleFastDelay)
        secondEnd.1()
        XCTAssertEqual(asked.last, "check auneme")
        pendingReplies.removeLast()("")

        // 1c. ACTIVITY_END arriving BEFORE inputTranscription uses the full settle delay, then shortens once text arrives.
        sock.server(#"{"voiceActivity": {"type": "ACTIVITY_START"}}"#)
        sock.server(#"{"voiceActivity": {"type": "ACTIVITY_END"}}"#)
        let emptyEnd = scheduled.removeFirst()
        XCTAssertEqual(emptyEnd.0, VoiceSession.bridgedSettleDelay)
        sock.server(#"{"serverContent": {"inputTranscription": {"text": "late piece"}}}"#)
        let lateEnd = scheduled.removeFirst()
        XCTAssertEqual(lateEnd.0, VoiceSession.bridgedSettleFastDelay)
        lateEnd.1()
        XCTAssertEqual(asked.last, "late piece")
        pendingReplies.removeLast()("")

        // 2. CLI reply starts stateless TTS; barge-in (new inputTranscription) cancels TTS and flushes playback.
        pendingReplies.removeFirst()("auneme is on feed-cards.")
        XCTAssertEqual(tts.bodies.count, 1)
        XCTAssertEqual(tts.bodies[0]["contents"][0]["parts"][0]["text"].string, "auneme is on feed-cards.")
        let ttsChunk = Data(repeating: 3, count: 200)
        tts.pendingCompletes[0].onEvent(["candidates": [["content": ["parts": [[
            "inlineData": ["mimeType": "audio/pcm;rate=24000", "data": .string(ttsChunk.base64EncodedString())],
        ]]]]]])
        XCTAssertEqual(playedAudio, [ttsChunk])
        XCTAssertEqual(bridged.state, .speaking)

        // User barges in mid-stream.
        sock.server(#"{"serverContent": {"inputTranscription": {"text": "actually stop"}, "turnComplete": true}}"#)
        XCTAssertEqual(tts.cancelled, 1)
        XCTAssertGreaterThanOrEqual(interruptions, 1)
        XCTAssertEqual(asked.last, "actually stop")

        // WAV-wrapped TTS response strips header and plays raw PCM only.
        pendingReplies.removeFirst()("Stopped.")
        XCTAssertEqual(tts.bodies.count, 2)
        var wav = Data(repeating: 0, count: 44)
        wav.replaceSubrange(0..<4, with: Data("RIFF".utf8))
        wav.replaceSubrange(8..<12, with: Data("WAVE".utf8))
        wav.replaceSubrange(36..<40, with: Data("data".utf8))
        let rawTail = Data(repeating: 5, count: 120)
        wav.append(rawTail)
        tts.pendingCompletes[1].onEvent(["candidates": [["content": ["parts": [[
            "inlineData": ["mimeType": "audio/wav", "data": .string(wav.base64EncodedString())],
        ]]]]]])
        tts.pendingCompletes[1].onComplete(.success(()))
        XCTAssertEqual(playedAudio.last, rawTail)

        // 3. Typed message while voice is ON routes ONLY through Supervisor bridge and speaks via stateless TTS.
        let clientBefore = sock.sent("clientContent").count
        bridged.sendText("check @auneme")
        XCTAssertEqual(asked.last?.hasPrefix("check @auneme"), true)
        XCTAssertTrue(postedLines.isEmpty)
        XCTAssertEqual(sock.sent("clientContent").count, clientBefore)
        pendingReplies.removeFirst()("auneme is idle.")
        XCTAssertEqual(tts.bodies.count, 3)
        XCTAssertEqual(tts.bodies[2]["contents"][0]["parts"][0]["text"].string, "auneme is idle.")
        tts.pendingCompletes[2].onComplete(.success(()))
        XCTAssertEqual(sock.sent("clientContent").count, clientBefore)

        // 4. Stray tool call is refused while bridged.
        sock.server(#"{"toolCall": {"functionCalls": [{"id": "bad1", "name": "list_agents", "args": {}}]}}"#)
        let badResp = sock.sent("toolResponse").last!["toolResponse"]["functionResponses"][0]
        XCTAssertFalse(badResp["response"]["error"].isNull)

        // 5. Bridge availability flip reconnects with standalone declarations.
        let socketsBeforeFlip = localSockets.count
        bridgeEnabled = false
        bridged.tick()
        XCTAssertEqual(localSockets.count, socketsBeforeFlip + 1)
        let standaloneDecls = localSockets.last!.sent[0]["setup"]["tools"][0]["functionDeclarations"].array
        XCTAssertGreaterThan(standaloneDecls.count, 1)
    }

    func testBridgedVoicePipelinesStreamingSentencesWithoutDuplication() {
        final class FakeTtsClient: VoiceTextClient {
            var bodies: [JSON] = []
            var cancelled = 0
            var pending: [(onEvent: (JSON) -> Void, onComplete: (Result<Void, Error>) -> Void)] = []
            func stream(apiKey: String, body: JSON,
                        onEvent: @escaping (JSON) -> Void,
                        onComplete: @escaping (Result<Void, Error>) -> Void) -> () -> Void {
                bodies.append(body)
                pending.append((onEvent, onComplete))
                return { self.cancelled += 1 }
            }
        }

        let tts = FakeTtsClient()
        var localSockets: [FakeSocket] = []
        let bridged = VoiceSession(
            tools: VoiceTools(source: agents),
            queue: nil,
            now: { [unowned self] in self.clock.time },
            after: { _, _ in },
            ttsClient: tts,
            makeSocket: { _ in
                let s = FakeSocket()
                localSockets.append(s)
                return s
            })

        var streamUpdates: [(String, Bool) -> Void] = []
        var interruptions = 0
        bridged.onInterrupted = { interruptions += 1 }
        bridged.useSupervisorBridge = { true }
        bridged.onAskSupervisorStreaming = { _, update in
            streamUpdates.append(update)
        }

        bridged.start(configuration, voiceOn: true)
        let sock = localSockets.last!
        sock.server(#"{"setupComplete": {}}"#)

        bridged.sendText("status of everything")
        XCTAssertEqual(streamUpdates.count, 1)
        let update = streamUpdates.removeFirst()

        // Incomplete sentence does not fire TTS yet.
        update("Weight is still running", false)
        XCTAssertEqual(tts.bodies.count, 0)

        // Sentence 1 completes while sentence 2 starts streaming -> TTS #1 fires immediately!
        update("Weight is still running tests. Peloton is", false)
        XCTAssertEqual(tts.bodies.count, 1)
        XCTAssertEqual(tts.bodies[0]["contents"][0]["parts"][0]["text"].string, "Weight is still running tests.")

        // Final update arrives while TTS #1 HTTP is still open -> queues sentence 2.
        update("Weight is still running tests. Peloton is also done.", true)
        XCTAssertEqual(tts.bodies.count, 1) // Waiting for TTS #1 HTTP stream to complete.

        // TTS #1 HTTP finishes -> immediately pipelines sentence 2 WITHOUT interrupting playback!
        let interruptionsBeforeSecond = interruptions
        tts.pending[0].onComplete(.success(()))
        XCTAssertEqual(tts.bodies.count, 2)
        XCTAssertEqual(tts.bodies[1]["contents"][0]["parts"][0]["text"].string, "Peloton is also done.")
        XCTAssertEqual(interruptions, interruptionsBeforeSecond)
        tts.pending[1].onComplete(.success(()))

        // Barge-in mid-stream cancels active TTS and silences late chunks from the interrupted turn.
        bridged.sendText("another check")
        let aborted = streamUpdates.removeFirst()
        aborted("First sentence finished. More", false)
        XCTAssertEqual(tts.bodies.count, 3)
        sock.server(#"{"voiceActivity": {"type": "ACTIVITY_START"}}"#)
        XCTAssertEqual(tts.cancelled, 1)
        aborted("First sentence finished. More text that must not speak.", true)
        XCTAssertEqual(tts.bodies.count, 3)
    }

    func testNotifyUserTool() {
        let agents = FakeAgents.standard()
        let tools = VoiceTools(source: agents)
        var actions: [String] = []
        tools.onAction = { actions.append($0) }

        var result: JSON = .null
        tools.run("notify_user", ["message": "Deploy is done.", "title": "Release", "target": "phone"]) { result = $0 }
        XCTAssertEqual(result["ok"], true)
        XCTAssertEqual(agents.notifications.count, 1)
        XCTAssertEqual(agents.notifications[0].title, "Release")
        XCTAssertEqual(agents.notifications[0].message, "Deploy is done.")
        XCTAssertEqual(agents.notifications[0].target, "phone")
        XCTAssertEqual(actions, ["Sent phone notification"])

        tools.run("notify_user", ["message": "   "]) { result = $0 }
        XCTAssertFalse(result["error"].string?.isEmpty ?? true)
        XCTAssertEqual(agents.notifications.count, 1)
    }

    func testTinyAsrModelPackMappingAndWordJoining() {
        XCTAssertEqual(TinyAsrModels.pack(for: "en-US"), .init(fileName: "en-es-it-pt.tzf.gz", langCode: "en"))
        XCTAssertEqual(TinyAsrModels.pack(for: "da-DK"), .init(fileName: "nl-sv-no-da-is-af.tzf.gz", langCode: "da"))
        XCTAssertEqual(TinyAsrModels.pack(for: "fr_FR"), .init(fileName: "fr-de.tzf.gz", langCode: "fr"))
        XCTAssertEqual(TinyAsrModels.pack(for: "nb-NO"), .init(fileName: "nl-sv-no-da-is-af.tzf.gz", langCode: "nb"))
        XCTAssertEqual(TinyAsrModels.pack(for: "xx-YY"), .init(fileName: "en-es-it-pt.tzf.gz", langCode: "en"))
        XCTAssertEqual(TinyAsrModels.unpackedFileName(for: "en-es-it-pt.tzf.gz"), "en-es-it-pt.tzf")

        let joined = TinyAsrModels.joinWords([
            ["text": "Check"],
            ["text": "FullDNA"],
            ["text": ".", "join": true],
            ["text": "Please"],
        ])
        XCTAssertEqual(joined, "Check FullDNA. Please")
    }

    func testLocalSttBridgedVoiceWithoutGeminiLive() {
        final class FakeRecognizer: SpeechRecognizer {
            var startedLanguage: String?
            var contextTitle: String = ""
            var contextDescription: String = ""
            var pushedChunks: [Data] = []
            var flushed = 0
            var stopped = 0

            var onReady: (() -> Void)?
            var onPartial: ((String) -> Void)?
            var onCommit: ((String) -> Void)?
            var onEndOfUtterance: ((Double) -> Void)?
            var onStatus: ((String) -> Void)?
            var onError: ((String) -> Void)?

            func start(
                language: String,
                contextTitle: String,
                contextDescription: String,
                onReady: @escaping () -> Void,
                onPartial: @escaping (String) -> Void,
                onCommit: @escaping (String) -> Void,
                onEndOfUtterance: @escaping (Double) -> Void,
                onStatus: @escaping (String) -> Void,
                onError: @escaping (String) -> Void
            ) {
                self.startedLanguage = language
                self.contextTitle = contextTitle
                self.contextDescription = contextDescription
                self.onReady = onReady
                self.onPartial = onPartial
                self.onCommit = onCommit
                self.onEndOfUtterance = onEndOfUtterance
                self.onStatus = onStatus
                self.onError = onError
            }

            func updateContext(title: String, description: String) {
                self.contextTitle = title
                self.contextDescription = description
            }

            func pushAudio(_ pcm16: Data) { pushedChunks.append(pcm16) }
            func flush() { flushed += 1 }
            func stop() { stopped += 1 }
        }

        final class FakeTtsClient: VoiceTextClient {
            var bodies: [JSON] = []
            var cancelled = 0
            func stream(apiKey: String, body: JSON,
                        onEvent: @escaping (JSON) -> Void,
                        onComplete: @escaping (Result<Void, Error>) -> Void) -> () -> Void {
                bodies.append(body)
                return { self.cancelled += 1 }
            }
        }

        let agents = FakeAgents.standard()
        let tools = VoiceTools(source: agents)
        let recognizer = FakeRecognizer()
        var socketsOpened = 0
        var scheduled: [() -> Void] = []
        let tts = FakeTtsClient()
        let session = VoiceSession(
            tools: tools,
            queue: nil,
            after: { _, block in scheduled.append(block) },
            ttsClient: tts,
            makeSpeechRecognizer: { recognizer },
            makeSocket: { _ in
                socketsOpened += 1
                return FakeSocket()
            }
        )

        var supervisorAsked: [String] = []
        var supervisorUpdates: [(String, Bool) -> Void] = []
        session.useSupervisorBridge = { true }
        session.onAskSupervisorStreaming = { msg, update in
            supervisorAsked.append(msg)
            supervisorUpdates.append(update)
        }

        // Works with an empty Gemini API key and opens ZERO Gemini Live WebSockets.
        let noKeyConfig = VoiceSession.Configuration(apiKey: "", voice: "Puck", prompt: "", language: "en-US")
        session.start(noKeyConfig, voiceOn: true)
        XCTAssertEqual(socketsOpened, 0)
        XCTAssertEqual(recognizer.startedLanguage, "en-US")
        XCTAssertTrue(recognizer.contextTitle.contains("crew"))
        XCTAssertTrue(recognizer.contextTitle.contains("auneme"))
        XCTAssertEqual(session.state, .connecting)

        recognizer.onReady?()
        XCTAssertEqual(session.state, .listening)

        // Mic PCM goes directly to the local recognizer.
        let pcm = Data(repeating: 0x10, count: 1280)
        session.sendAudio(pcm)
        XCTAssertEqual(recognizer.pushedChunks.count, 1)
        XCTAssertEqual(socketsOpened, 0)

        // Multi-sentence utterance: low EOU pauses flush until sentence 2 commits and high EOU arrives.
        recognizer.onPartial?("Check the tests")
        recognizer.onCommit?("Check the tests.")
        recognizer.onEndOfUtterance?(0.20) // Mid-thought pause -> cancels pending flush.
        let pendingAfterLowEou = scheduled
        scheduled.removeAll()
        pendingAfterLowEou.forEach { $0() }
        XCTAssertEqual(supervisorAsked.count, 0)

        recognizer.onPartial?("And push if green")
        recognizer.onCommit?("And push if green.")
        recognizer.onEndOfUtterance?(0.94)
        let pendingAfterHighEou = scheduled
        scheduled.removeAll()
        pendingAfterHighEou.forEach { $0() }
        XCTAssertEqual(supervisorAsked, ["Check the tests. And push if green."])
        supervisorUpdates.removeFirst()("All tests passed.", true)
        // With empty Gemini key, TTS silently skips instead of failing.
        XCTAssertEqual(tts.bodies.count, 0)

        // With a Gemini key present, TTS speaks replies and partial local STT triggers barge-in.
        session.start(VoiceSession.Configuration(apiKey: "tts-key", voice: "Puck", prompt: "", language: "en-US"), voiceOn: true)
        XCTAssertEqual(socketsOpened, 0)
        recognizer.onReady?()
        recognizer.onCommit?("Status report.")
        recognizer.onEndOfUtterance?(0.95)
        let flushNow = scheduled
        scheduled.removeAll()
        flushNow.forEach { $0() }
        XCTAssertEqual(supervisorAsked.count, 2)
        supervisorUpdates.removeFirst()("Everything is running cleanly.", true)
        XCTAssertEqual(tts.bodies.count, 1)

        recognizer.onPartial?("Wait")
        XCTAssertEqual(tts.cancelled, 1)

        // Muting flushes local STT; turning voice off stops it cleanly.
        session.setMuted(true)
        XCTAssertEqual(recognizer.flushed, 1)
        session.setVoiceOn(false)
        XCTAssertGreaterThanOrEqual(recognizer.stopped, 1)
    }

    func testKokoroSpeakerMappingNormalizationAndPcm() {
        XCTAssertEqual(KokoroModels.speakerId(for: "Puck"), 18)
        XCTAssertEqual(KokoroModels.speakerId(for: "Kore"), 5)
        XCTAssertEqual(KokoroModels.speakerId(for: "Aoede"), 1)
        XCTAssertEqual(KokoroModels.speakerId(for: "Fenrir"), 14)
        XCTAssertEqual(KokoroModels.speakerId(for: "Leda"), 3)
        XCTAssertEqual(KokoroModels.speakerId(for: "bf_emma"), 21)
        XCTAssertEqual(KokoroModels.speakerId(for: "unknown"), 18)

        let norm = KokoroModels.normalizeText("PR #19 passed 100% on FullDNA (v2.0.4) — `crewd` is OK!")
        XCTAssertTrue(norm.contains("p r"), norm)
        XCTAssertTrue(norm.contains("number nineteen"), norm)
        XCTAssertTrue(norm.contains("one hundred percent"), norm)
        XCTAssertTrue(norm.contains("full d n a"), norm)
        XCTAssertTrue(norm.contains("crew d"), norm)
        XCTAssertFalse(norm.contains("`"), norm)

        let samples: [Float] = [-1.5, 0.0, 1.5]
        let pcm = samples.withUnsafeBufferPointer { KokoroModels.floatToPcm16($0) }
        XCTAssertEqual(pcm.count, 6)
        pcm.withUnsafeBytes { raw in
            XCTAssertEqual(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: 0, as: Int16.self)), -32767)
            XCTAssertEqual(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: 2, as: Int16.self)), 0)
            XCTAssertEqual(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: 4, as: Int16.self)), 32767)
        }
    }

    func testLocalSttAndLocalTtsWorkEndToEndWithZeroGeminiKey() {
        final class FakeRecognizer: SpeechRecognizer {
            var onReady: (() -> Void)?
            var onPartial: ((String) -> Void)?
            var onCommit: ((String) -> Void)?
            var onEndOfUtterance: ((Double) -> Void)?
            func start(
                language: String, contextTitle: String, contextDescription: String,
                onReady: @escaping () -> Void, onPartial: @escaping (String) -> Void,
                onCommit: @escaping (String) -> Void, onEndOfUtterance: @escaping (Double) -> Void,
                onStatus: @escaping (String) -> Void, onError: @escaping (String) -> Void
            ) {
                self.onReady = onReady
                self.onPartial = onPartial
                self.onCommit = onCommit
                self.onEndOfUtterance = onEndOfUtterance
            }
            func updateContext(title: String, description: String) {}
            func pushAudio(_ pcm16: Data) {}
            func flush() {}
            func stop() {}
        }

        final class FakeSynthesizer: SpeechSynthesizer {
            struct Req {
                let text: String
                let voice: String
                let onChunk: (Data) -> Void
                let onComplete: (Result<Void, Error>) -> Void
            }
            var requests: [Req] = []
            var cancels = 0

            func synthesize(
                text: String, voice: String, speed: Float,
                onChunk: @escaping (Data) -> Void,
                onStatus: @escaping (String) -> Void,
                onComplete: @escaping (Result<Void, Error>) -> Void
            ) {
                requests.append(Req(text: text, voice: voice, onChunk: onChunk, onComplete: onComplete))
            }
            func cancel() { cancels += 1 }
        }

        let agents = FakeAgents.standard()
        let tools = VoiceTools(source: agents)
        let recognizer = FakeRecognizer()
        let synth = FakeSynthesizer()
        var socketsOpened = 0
        var playedAudio: [Data] = []
        var scheduled: [() -> Void] = []

        let session = VoiceSession(
            tools: tools,
            queue: nil,
            after: { _, block in scheduled.append(block) },
            makeSpeechRecognizer: { recognizer },
            makeSpeechSynthesizer: { synth },
            makeSocket: { _ in
                socketsOpened += 1
                return FakeSocket()
            }
        )
        session.onAudio = { playedAudio.append($0) }
        session.useSupervisorBridge = { true }
        session.onAskSupervisorStreaming = { _, update in
            update("Build is green. Ready to ship.", true)
        }

        // Completely offline: empty Gemini key, zero WebSockets, zero cloud TTS.
        session.start(.init(apiKey: "", voice: "Kore", prompt: "", language: "en-US"), voiceOn: true)
        XCTAssertEqual(socketsOpened, 0)
        recognizer.onReady?()
        XCTAssertEqual(session.state, .listening)

        recognizer.onCommit?("Status?")
        recognizer.onEndOfUtterance?(0.96)
        let flush = scheduled
        scheduled.removeAll()
        flush.forEach { $0() }

        XCTAssertEqual(synth.requests.count, 1)
        XCTAssertEqual(synth.requests[0].voice, "Kore")
        XCTAssertEqual(synth.requests[0].text, "Build is green. Ready to ship.")

        let chunk = Data(repeating: 0x05, count: 960)
        synth.requests[0].onChunk(chunk)
        XCTAssertEqual(playedAudio, [chunk])
        XCTAssertEqual(session.state, .speaking)

        // Barge-in cancels on-device Kokoro synthesis immediately.
        recognizer.onPartial?("Wait")
        XCTAssertGreaterThanOrEqual(synth.cancels, 1)
        XCTAssertEqual(session.state, .listening)
    }
}
