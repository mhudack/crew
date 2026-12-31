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

    func testPromptIsThere() throws {
        let prompt = try String(contentsOf: shareVoice.appendingPathComponent("prompt.md"), encoding: .utf8)
        XCTAssertTrue(prompt.contains("[crew]"))
    }
}

final class VoiceCatalogTests: XCTestCase {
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

    func testChosenLanguageAndVoices() {
        XCTAssertEqual(VoiceCatalog.defaultVoice, "Puck")
        XCTAssertTrue(VoiceCatalog.voices.contains("Kore"))
        XCTAssertEqual(VoiceCatalog.language(code: "da-DK").name, "Danish")
        XCTAssertEqual(VoiceCatalog.language(code: "en-GB").code, "en-GB")
        XCTAssertEqual(VoiceCatalog.language(Locale(identifier: "pt_BR")).code, "pt-BR")
        XCTAssertTrue(VoiceCatalog.languages.contains("en-US"))
    }
}

// MARK: Fakes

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

final class FakeRecognizer: SpeechRecognizer {
    var startedLanguage: String?
    var contextTitle = ""
    var contextDescription = ""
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

final class FakeSynthesizer: SpeechSynthesizer {
    struct Req {
        let text: String
        let voice: String
        let speed: Float
        let onChunk: (Data) -> Void
        let onStatus: (String) -> Void
        let onComplete: (Result<Void, Error>) -> Void
    }
    var requests: [Req] = []
    var cancels = 0

    func synthesize(
        text: String,
        voice: String,
        speed: Float,
        onChunk: @escaping (Data) -> Void,
        onStatus: @escaping (String) -> Void,
        onComplete: @escaping (Result<Void, Error>) -> Void
    ) {
        requests.append(Req(text: text, voice: voice, speed: speed,
                            onChunk: onChunk, onStatus: onStatus, onComplete: onComplete))
    }

    func cancel() { cancels += 1 }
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

        let r2 = run("create", ["agent": "codex", "folder": "FullDNA", "computer": "devbox"])
        XCTAssertEqual(r2["ok"], true)
        XCTAssertEqual(agents.created.last?.computerId, "c-devbox")
        XCTAssertEqual(agents.created.last?.folder, "~/Projects/FullDNA")

        XCTAssertEqual(run("create", ["agent": "claude", "computer": "mini"])["error"], "mini can't be reached right now")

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

    func testNotifyUserTool() {
        var actions: [String] = []
        tools.onAction = { actions.append($0) }

        let result = run("notify_user", ["message": "Deploy is done.", "title": "Release", "target": "phone"])
        XCTAssertEqual(result["ok"], true)
        XCTAssertEqual(agents.notifications.count, 1)
        XCTAssertEqual(agents.notifications[0].title, "Release")
        XCTAssertEqual(agents.notifications[0].message, "Deploy is done.")
        XCTAssertEqual(agents.notifications[0].target, "phone")
        XCTAssertEqual(actions, ["Sent phone notification"])

        let empty = run("notify_user", ["message": "   "])
        XCTAssertFalse(empty["error"].string?.isEmpty ?? true)
        XCTAssertEqual(agents.notifications.count, 1)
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

// MARK: Local-only VoiceSession (TinyASR STT + Kokoro-82M TTS + Supervisor bridge)

final class VoiceSessionTests: XCTestCase {
    private var agents: FakeAgents!
    private var clock: Clock!
    private var recognizer: FakeRecognizer!
    private var synthesizer: FakeSynthesizer!
    private var session: VoiceSession!
    private var played: [Data] = []
    private var interruptions = 0
    private var states: [VoiceState] = []

    override func setUp() {
        agents = FakeAgents.standard()
        clock = Clock()
        recognizer = FakeRecognizer()
        synthesizer = FakeSynthesizer()
        let tools = VoiceTools(source: agents, now: { [unowned self] in self.clock.time })
        session = VoiceSession(
            tools: tools,
            queue: nil,
            now: { [unowned self] in self.clock.time },
            after: { [unowned self] delay, block in self.clock.scheduled.append((self.clock.time + delay, block)) },
            makeSpeechRecognizer: { [unowned self] in self.recognizer },
            makeSpeechSynthesizer: { [unowned self] in self.synthesizer }
        )
        session.onAudio = { [unowned self] in self.played.append($0) }
        session.onInterrupted = { [unowned self] in self.interruptions += 1 }
        session.onState = { [unowned self] in self.states.append($0) }
    }

    func testRequiresSupervisorBridgeWhenDisconnected() {
        session.useSupervisorBridge = { false }
        session.start(.init(voice: "Puck", language: "en-US"), voiceOn: true)
        XCTAssertEqual(session.state, .error("Connect to a computer running Crew to use voice."))
        XCTAssertFalse(session.isOn)

        session.sendText("status?")
        XCTAssertEqual(session.state, .error("Connect to a computer running Crew to use the Supervisor."))
    }

    func testWithMentionsMatchesLongestNameAndFuzzyWord() {
        let list = [
            VoiceAgent(id: "1", name: "Crew", agent: "Claude Code", folder: "~/Work/crew", computer: "mac", state: .idle),
            VoiceAgent(id: "2", name: "Crew iOS", agent: "Codex", folder: "~/Work/crew/ios", computer: "mac", state: .working),
            VoiceAgent(id: "3", name: "FullDNA", agent: "Claude Code", folder: "~/Projects/FullDNA", computer: "hetzner", state: .idle),
        ]
        let out = VoiceSession.withMentions("tell @Crew iOS to test, check @fulldna, email mike@hudack.com", agents: list)
        let header = out.components(separatedBy: "\n").first ?? ""
        XCTAssertTrue(header.contains("Crew iOS (2, on mac, working)"), header)
        XCTAssertTrue(header.contains("FullDNA (3, on hetzner, idle)"), header)
        XCTAssertFalse(header.contains("Crew (1,"), header)
        XCTAssertFalse(header.contains("hudack.com"), header)
    }

    func testAdoptTranscriptPreservesStableIDsAndImages() {
        session.adoptTranscript([
            ["key": "a", "kind": "you", "text": "from the laptop", "at": 1, "images": ["/tmp/shot.png"]],
            ["key": "b", "kind": "crew", "text": "Hello, laptop.", "at": 2],
            ["key": "e", "kind": "event", "event": "finished", "at": 3],
        ])
        XCTAssertEqual(session.transcript.map(\.text), ["from the laptop", "Hello, laptop."])
        XCTAssertEqual(session.transcript.map(\.key), ["a", "b"])
        XCTAssertEqual(session.transcript[0].images, ["/tmp/shot.png"])
        let ids = session.transcript.map(\.id)
        session.adoptTranscript([
            ["key": "a", "kind": "you", "text": "from the laptop", "at": 1, "images": [["path": "/tmp/shot.png"]]],
            ["key": "b", "kind": "crew", "text": "Hello, laptop.", "at": 2],
        ])
        XCTAssertEqual(session.transcript.map(\.id), ids)
        XCTAssertEqual(session.transcript[0].images, ["/tmp/shot.png"])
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

    func testLocalSttAndLocalTtsEndToEndStreamingBargeInAndControls() {
        var asked: [String] = []
        var streamUpdates: [(String, Bool) -> Void] = []
        session.useSupervisorBridge = { true }
        session.onAskSupervisorStreaming = { msg, update in
            asked.append(msg)
            streamUpdates.append(update)
        }

        // Starts TinyASR with agent/computer context biasing and no cloud API keys.
        session.start(.init(voice: "Kore", language: "en-US"), voiceOn: true)
        XCTAssertEqual(recognizer.startedLanguage, "en-US")
        XCTAssertTrue(recognizer.contextTitle.contains("crew"))
        XCTAssertTrue(recognizer.contextTitle.contains("auneme"))
        XCTAssertEqual(session.state, .connecting)

        // No mic audio pushed before recognizer signals ready.
        let pcm = Data(repeating: 0x10, count: 1280)
        session.sendAudio(pcm)
        XCTAssertTrue(recognizer.pushedChunks.isEmpty)

        recognizer.onReady?()
        XCTAssertEqual(session.state, .listening)
        session.sendAudio(pcm)
        XCTAssertEqual(recognizer.pushedChunks.count, 1)

        // Mid-thought low EOU holds flush so multi-sentence speech stays together.
        recognizer.onPartial?("Check the tests")
        recognizer.onCommit?("Check the tests.")
        recognizer.onEndOfUtterance?(0.20)
        clock.advance(1.0)
        XCTAssertTrue(asked.isEmpty)

        // High EOU flushes combined utterance to Supervisor after settle delay.
        recognizer.onPartial?("And push if green")
        recognizer.onCommit?("And push if green.")
        recognizer.onEndOfUtterance?(0.94)
        clock.advance(VoiceSession.bridgedSettleFastDelay + 0.01)
        XCTAssertEqual(asked, ["Check the tests. And push if green."])
        XCTAssertEqual(session.state, .thinking)

        // Sentence-pipelined Kokoro synthesis: sentence 1 speaks before isFinal, sentence 2 queues without interruption.
        let update1 = streamUpdates.removeFirst()
        update1("Weight is still running", false)
        XCTAssertEqual(synthesizer.requests.count, 0)

        update1("Weight is still running tests. Peloton is", false)
        XCTAssertEqual(synthesizer.requests.count, 1)
        XCTAssertEqual(synthesizer.requests[0].voice, "Kore")
        XCTAssertEqual(synthesizer.requests[0].text, "Weight is still running tests.")

        let chunk1 = Data(repeating: 0x05, count: 960)
        synthesizer.requests[0].onChunk(chunk1)
        XCTAssertEqual(played, [chunk1])
        XCTAssertEqual(session.state, .speaking)

        update1("Weight is still running tests. Peloton is also done.", true)
        XCTAssertEqual(synthesizer.requests.count, 1, "waits for sentence 1 synthesis to complete")

        let interruptsBeforeNext = interruptions
        synthesizer.requests[0].onComplete(.success(()))
        XCTAssertEqual(synthesizer.requests.count, 2)
        XCTAssertEqual(synthesizer.requests[1].text, "Peloton is also done.")
        XCTAssertEqual(interruptions, interruptsBeforeNext)
        synthesizer.requests[1].onComplete(.success(()))
        XCTAssertEqual(session.state, .listening)

        // Barge-in on partial local STT cancels active Kokoro synthesis and silences late chunks from that turn.
        session.sendText("another check")
        let update2 = streamUpdates.removeFirst()
        update2("First sentence finished. More", false)
        XCTAssertEqual(synthesizer.requests.count, 3)
        let cancelsBefore = synthesizer.cancels
        recognizer.onPartial?("Wait")
        XCTAssertGreaterThan(synthesizer.cancels, cancelsBefore)
        update2("First sentence finished. More text that must not speak.", true)
        XCTAssertEqual(synthesizer.requests.count, 3)

        // Agent changes update TinyASR context biasing.
        agents.voiceAgents.append(
            VoiceAgent(id: "d/3", name: "DoubleTalk", agent: "Claude Code", folder: "~/Work/dt", computer: "mac", state: .idle)
        )
        session.agentsChanged()
        XCTAssertTrue(recognizer.contextTitle.contains("DoubleTalk"))

        // Mute flushes local STT and blocks mic audio; pause interrupts; voice off stops cleanly.
        session.setMuted(true)
        XCTAssertEqual(recognizer.flushed, 1)
        session.sendAudio(pcm)
        XCTAssertEqual(recognizer.pushedChunks.count, 1)
        session.setMuted(false)
        session.sendAudio(pcm)
        XCTAssertEqual(recognizer.pushedChunks.count, 2)

        session.setPaused(true)
        XCTAssertEqual(recognizer.flushed, 2)
        session.setPaused(false)

        session.setVoiceOn(false)
        XCTAssertGreaterThanOrEqual(recognizer.stopped, 1)
        XCTAssertEqual(session.state, .off)
    }
}
