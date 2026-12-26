@testable import CrewKit
import XCTest

final class OutgoingMessageQueueTests: XCTestCase {
    private func makeAgent(phase: String, running: Bool = true, busy: Bool = false, activity: String = "") -> Agent {
        let resolvedActivity = activity.isEmpty ? (phase == "working" ? "working" : (phase == "blocked" ? "blocked" : "idle")) : activity
        return Agent([
            "id": "a1",
            "agent": "claude",
            "dir": "/home/dev/project",
            "name": "crew",
            "started": true,
            "running": CBOR(running),
            "busy": CBOR(busy),
            "activity": CBOR(resolvedActivity),
        ])
    }

    func testInitialStatusReflectsConnectionAndBusyState() {
        let idle = makeAgent(phase: "idle")
        let working = makeAgent(phase: "working", busy: true)
        let blocked = makeAgent(phase: "blocked")

        XCTAssertEqual(
            OutgoingMessagePolicy.initialStatus(connected: false, agent: idle, hasBlockingEarlierMessage: false, awaitingTurnStart: false),
            .waitingForConnection
        )
        XCTAssertEqual(
            OutgoingMessagePolicy.initialStatus(connected: true, agent: working, hasBlockingEarlierMessage: false, awaitingTurnStart: false),
            .queuedWhileBusy
        )
        XCTAssertEqual(
            OutgoingMessagePolicy.initialStatus(connected: true, agent: blocked, hasBlockingEarlierMessage: false, awaitingTurnStart: false),
            .queuedWhileBusy
        )
        XCTAssertEqual(
            OutgoingMessagePolicy.initialStatus(connected: true, agent: idle, hasBlockingEarlierMessage: true, awaitingTurnStart: false),
            .queuedWhileBusy
        )
        XCTAssertEqual(
            OutgoingMessagePolicy.initialStatus(connected: true, agent: idle, hasBlockingEarlierMessage: false, awaitingTurnStart: true),
            .queuedWhileBusy
        )
        XCTAssertEqual(
            OutgoingMessagePolicy.initialStatus(connected: true, agent: idle, hasBlockingEarlierMessage: false, awaitingTurnStart: false),
            .sending(detail: "Sending…")
        )
    }

    func testCanStartDeliveryRespectsForceImmediateAndIdleTransition() {
        let idle = makeAgent(phase: "idle")
        let working = makeAgent(phase: "working", busy: true)

        XCTAssertFalse(
            OutgoingMessagePolicy.canStartDelivery(
                status: .queuedWhileBusy,
                forceImmediate: false,
                connected: true,
                agent: working,
                isAnotherMessageSending: false,
                awaitingTurnStart: false
            )
        )
        XCTAssertTrue(
            OutgoingMessagePolicy.canStartDelivery(
                status: .queuedWhileBusy,
                forceImmediate: true,
                connected: true,
                agent: working,
                isAnotherMessageSending: false,
                awaitingTurnStart: false
            )
        )
        XCTAssertTrue(
            OutgoingMessagePolicy.canStartDelivery(
                status: .queuedWhileBusy,
                forceImmediate: false,
                connected: true,
                agent: idle,
                isAnotherMessageSending: false,
                awaitingTurnStart: false
            )
        )
        XCTAssertFalse(
            OutgoingMessagePolicy.canStartDelivery(
                status: .waitingForConnection,
                forceImmediate: false,
                connected: false,
                agent: idle,
                isAnotherMessageSending: false,
                awaitingTurnStart: false
            )
        )
        XCTAssertFalse(
            OutgoingMessagePolicy.canStartDelivery(
                status: .waitingForConnection,
                forceImmediate: false,
                connected: true,
                agent: working,
                isAnotherMessageSending: false,
                awaitingTurnStart: false
            )
        )
    }

    func testMatchesDeliveredTextAndImageMessagesWithoutDuplicateClaims() {
        let items: [TranscriptItem] = [
            TranscriptItem(["id": "u1", "kind": "user", "text": "yes"]),
            TranscriptItem(["id": "a1", "kind": "assistant", "text": "Done"]),
            TranscriptItem(["id": "u2", "kind": "user", "text": "yes"]),
            TranscriptItem(["id": "u3", "kind": "user", "text": "check screenshot", "images": ["/tmp/crew-paste-abc.jpg"]]),
        ].compactMap { $0 }
        let turns = TranscriptTurn.group(items: items, agentIsWorking: false)
        XCTAssertEqual(turns.count, 3)

        // Second "yes" ignores baseline u1 and matches u2 cleanly.
        let matchedText = OutgoingMessagePolicy.matchTurn(
            text: "  yes \n ",
            remotePaths: [],
            hasImages: false,
            baselineUserItemIDs: ["u1"],
            turns: turns,
            claimedTurnIDs: []
        )
        XCTAssertEqual(matchedText?.id, "u2")

        // Image match resolves by remote path basename.
        let matchedImage = OutgoingMessagePolicy.matchTurn(
            text: "check screenshot",
            remotePaths: ["/tmp/crew-paste-abc.jpg"],
            hasImages: true,
            baselineUserItemIDs: ["u1", "u2"],
            turns: turns,
            claimedTurnIDs: ["u2"]
        )
        XCTAssertEqual(matchedImage?.id, "u3")
    }

    func testPersistedOutgoingMessageRoundTrips() throws {
        let record = PersistedOutgoingMessage(
            id: UUID(),
            agentID: "a1",
            createdAt: Date(timeIntervalSince1970: 1_750_000_000),
            text: "Please rerun tests",
            imageFileNames: ["img1.jpg"],
            forceImmediate: false,
            failedReason: "Connection dropped",
            uncertainDelivery: true
        )
        let data = try JSONEncoder().encode([record])
        let decoded = try JSONDecoder().decode([PersistedOutgoingMessage].self, from: data)
        XCTAssertEqual(decoded, [record])
    }

    func testCachedHostSessionsRoundTripsAndClearsTransientAlerts() throws {
        let blocked = Agent([
            "id": "a1",
            "agent": "claude",
            "dir": "/home/dev/Code/crew",
            "name": "crew",
            "title": "Fix launch jump",
            "skip": true,
            "started": true,
            "running": true,
            "busy": true,
            "attention": true,
            "activity": "blocked",
            "msg": "Allow bash?",
            "failed": true,
        ])
        let snapshot = CachedHostSessions(
            home: "/home/dev",
            liveAgents: [blocked],
            recent: ["/home/dev/Code/crew"]
        )
        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(CachedHostSessions.self, from: data)
        XCTAssertEqual(decoded, snapshot)
        XCTAssertEqual(decoded.displayPath("/home/dev/Code/crew"), "~/Code/crew")

        let restored = try XCTUnwrap(decoded.agents.first?.toPlaceholderAgent())
        XCTAssertEqual(restored.id, "a1")
        XCTAssertEqual(restored.name, "crew")
        XCTAssertEqual(restored.title, "Fix launch jump")
        XCTAssertTrue(restored.skipPermissions)
        XCTAssertFalse(restored.needsYou)
        XCTAssertFalse(restored.busy)
        XCTAssertFalse(restored.attention)
        XCTAssertFalse(restored.failed)
    }
}
