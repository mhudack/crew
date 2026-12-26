@testable import CrewKit
import XCTest

final class ShareSnapshotTests: XCTestCase {
    func testSnapshotRoundTripsAndResolvesPrimary() throws {
        let computers = [
            ShareComputer(id: "c1", name: "Hetzner", address: "dev@hetzner", hostKey: "ssh-ed25519 AAAA"),
            ShareComputer(id: "c2", name: "MacBook", address: "mike@macbook", hostKey: nil),
        ]
        let agents = [
            ShareAgent(
                computerID: "c1",
                computerName: "Hetzner",
                agentID: "a1",
                name: "fulldna",
                directory: "~/Code/FullDNA",
                agentCLI: "agy",
                phase: "working",
                title: "Tighten food header"
            ),
            ShareAgent(
                computerID: "c2",
                computerName: "MacBook",
                agentID: "a2",
                name: "crew",
                directory: "~/Code/crew",
                agentCLI: "claude",
                phase: "idle",
                title: ""
            ),
        ]
        let snapshot = ShareSnapshot(
            computers: computers,
            agents: agents,
            sessionOrder: ["c2/a2", "c1/a1"],
            supervisorPrimaryID: "c2",
            supervisorAgent: "codex",
            supervisorDevice: "ab12cd34",
            updatedAt: 1_700_000_000
        )

        let data = try XCTUnwrap(snapshot.encoded())
        let decoded = try XCTUnwrap(ShareSnapshot.decoded(data))
        XCTAssertEqual(decoded, snapshot)
        XCTAssertEqual(decoded.resolvedSupervisorPrimary?.id, "c2")
        XCTAssertTrue(decoded.contains(.supervisor))
        XCTAssertTrue(decoded.contains(.agent(computerID: "c1", agentID: "a1")))
        XCTAssertFalse(decoded.contains(.agent(computerID: "c1", agentID: "missing")))

        // Falls back to first computer if configured primary was removed.
        var fallback = decoded
        fallback.supervisorPrimaryID = "deleted"
        XCTAssertEqual(fallback.resolvedSupervisorPrimary?.id, "c1")
    }

    func testShareDestinationRoundTrips() throws {
        let targets: [ShareDestination] = [
            .supervisor,
            .agent(computerID: "c1", agentID: "a9"),
        ]
        for target in targets {
            let data = try JSONEncoder().encode(target)
            let decoded = try JSONDecoder().decode(ShareDestination.self, from: data)
            XCTAssertEqual(decoded, target)
        }
    }

    func testMergingLiveAgentsPreservesOrderAndOtherComputers() {
        let computers = [
            ShareComputer(id: "c1", name: "Hetzner", address: "dev@hetzner"),
            ShareComputer(id: "c2", name: "MacBook", address: "mike@macbook"),
        ]
        let initial = ShareSnapshot(
            computers: computers,
            agents: [
                ShareAgent(computerID: "c2", computerName: "MacBook", agentID: "m1", name: "mac-agent", directory: "~/app", agentCLI: "claude", phase: "idle"),
                ShareAgent(computerID: "c1", computerName: "Hetzner", agentID: "old", name: "old-agent", directory: "~/old", agentCLI: "codex", phase: "stopped"),
            ],
            sessionOrder: ["c1/new2", "c2/m1", "c1/new1"]
        )

        let live1 = Agent([
            "id": "new1", "agent": "agy", "dir": "/home/dev/Code/FullDNA",
            "name": "fulldna", "title": "Working", "started": true, "running": true, "activity": "working",
        ])
        let live2 = Agent([
            "id": "new2", "agent": "claude", "dir": "/home/dev/Code/crew",
            "name": "crew", "title": "Share sheet", "started": true, "running": true, "activity": "idle",
        ])
        let merged = initial.mergingLiveAgents([live1, live2], forComputerID: "c1") { path in
            path.replacingOccurrences(of: "/home/dev", with: "~")
        }

        XCTAssertEqual(merged.agents.map(\.id), ["c1/new2", "c2/m1", "c1/new1"])
        XCTAssertEqual(merged.agents[0].directory, "~/Code/crew")
        XCTAssertEqual(merged.agents[2].agentPhase, .working)
        XCTAssertNil(merged.agent(computerID: "c1", agentID: "old"))
    }

    func testFilteringAgentsAndSupervisor() {
        let snapshot = ShareSnapshot(
            computers: [
                ShareComputer(id: "c1", name: "Hetzner", address: "dev@hetzner"),
                ShareComputer(id: "c2", name: "Studio", address: "mike@studio"),
            ],
            agents: [
                ShareAgent(computerID: "c1", computerName: "Hetzner", agentID: "a1", name: "fulldna", directory: "~/Code/FullDNA", agentCLI: "agy", phase: "idle", title: "Food log"),
                ShareAgent(computerID: "c2", computerName: "Studio", agentID: "a2", name: "perfectalbum", directory: "~/Code/PerfectAlbum", agentCLI: "codex", phase: "working", title: "Photo ranker"),
            ],
            supervisorPrimaryID: "c1",
            supervisorAgent: "claude"
        )

        XCTAssertEqual(snapshot.filteredAgents(matching: "").count, 2)
        XCTAssertEqual(snapshot.filteredAgents(matching: "hetzner agy").map(\.agentID), ["a1"])
        XCTAssertEqual(snapshot.filteredAgents(matching: "ranker").map(\.agentID), ["a2"])
        XCTAssertTrue(snapshot.supervisorMatches(query: ""))
        XCTAssertTrue(snapshot.supervisorMatches(query: "sup"))
        XCTAssertTrue(snapshot.supervisorMatches(query: "hetzner"))
        XCTAssertFalse(snapshot.supervisorMatches(query: "studio"))
    }
}
