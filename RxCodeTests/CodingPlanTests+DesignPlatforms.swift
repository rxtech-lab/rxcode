import AppKit
import XCTest
import RxCodeCore
@testable import RxCode

extension CodingPlanTests {
    // MARK: - Platform Selection, Legacy Decoding & macOS Flow

    func testPlatformSelectionGateManualEditAndSynchronousRunReservation() async throws {
        let room = try savedDesignRoom(markdown: "Intro.\n\n" + PlanVisualBlock.Kind.designStudio.fenced("Create a design."))
        // Post-debate drafting waits when no platform is saved.
        state.draftDesignIfRequested(room: room, cwd: repo.path)
        XCTAssertTrue(room.awaitingDesignPlatform)
        XCTAssertNil(room.designRunID)
        XCTAssertNil(room.plan.designPlatform)

        // Manual plan edit keeps waiting until platform is chosen.
        let lastVersionID = try XCTUnwrap(room.plan.versions.last?.id)
        try state.reviseCodingPlan(
            room,
            base: lastVersionID,
            text: "Updated.\n\n" + PlanVisualBlock.Kind.designStudio.fenced("Updated design."),
            askHost: false,
            cwd: repo.path
        )
        XCTAssertTrue(room.awaitingDesignPlatform)
        XCTAssertNil(room.designRunID)

        // First confirmation synchronously saves platform, reserves designRunID, opens studio, and blocks a racing second call.
        let mock = try designFixture()
        let speaker = backend(.codex)
        await answer(fenced(DesignOutline(mock).json), using: speaker)
        for s in mock.screens { await answer(fenced(DesignReply.json(s)), using: speaker) }

        var openCount = 0
        let firstAccepted = try state.confirmDesignPlatform(.iOS, mode: .draftWithAgent, room: room, cwd: repo.path) {
            openCount += 1
        }
        let reservedRun = room.designRunID
        let secondAccepted = try state.confirmDesignPlatform(.web, mode: .startFromScratch, room: room, cwd: repo.path) {
            openCount += 1
        }
        XCTAssertTrue(firstAccepted)
        XCTAssertFalse(secondAccepted, "A racing confirmation while a run is reserved must be rejected.")
        XCTAssertEqual(openCount, 1)
        XCTAssertNotNil(reservedRun)
        XCTAssertEqual(room.designRunID, reservedRun)
        XCTAssertEqual(room.plan.designPlatform, .iOS)
        XCTAssertEqual(state.threadStore.codingPlan(for: room.plan.id.uuidString)?.designPlatform, .iOS)

        await room.designTask?.value
        XCTAssertEqual(room.designVersions.count, 1)
        XCTAssertEqual(room.designVersions.first?.platform, .iOS)
    }

    func testLegacyNativeRecordsDecodeWithoutPlatformAndMacOSUsesNativePipeline() throws {
        let legacyRoom = try savedDesignRoom()
        let mock = try designFixture()
        let encoded = try JSONEncoder().encode(mock)
        let version = DesignVersion(
            id: UUID(),
            planID: legacyRoom.plan.id,
            number: 1,
            createdAt: .now,
            platform: .iOS,
            mock: mock,
            data: encoded,
            web: nil
        )
        let legacyRecord = DesignVersionRecord(version)
        legacyRecord.platformRaw = nil
        legacyRecord.webMetadataData = nil
        let decoded = try legacyRecord.version()
        XCTAssertEqual(decoded.platform, .iOS, "Legacy native records without platformRaw default to iOS.")
        XCTAssertEqual(decoded.mock, mock)
        XCTAssertNil(decoded.web)

        let macRoom = try savedDesignRoom()
        var opened = false
        let accepted = try state.confirmDesignPlatform(.macOS, mode: .startFromScratch, room: macRoom, cwd: repo.path) {
            opened = true
        }
        XCTAssertTrue(accepted)
        XCTAssertTrue(opened)
        XCTAssertEqual(macRoom.plan.designPlatform, .macOS)
        XCTAssertEqual(macRoom.resolvedDesignPlatform, .macOS)
        XCTAssertEqual(macRoom.designVersions.count, 1)
        XCTAssertEqual(macRoom.designVersions.first?.platform, .macOS)
        XCTAssertEqual(macRoom.designVersions.first?.mock?.screens.count, 1)
    }

    func testLiveDesignHostDrawsAndReworksThreeScreens() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let name = env["RXCODE_TEST_DESIGN_PROVIDER"], let provider = AgentProvider(rawValue: name) else {
            throw XCTSkip("Set RXCODE_TEST_DESIGN_PROVIDER and RXCODE_TEST_DESIGN_MODEL to exercise an authenticated planning host.")
        }
        executionTimeAllowance = 1200
        let modelID = try XCTUnwrap(env["RXCODE_TEST_DESIGN_MODEL"])
        if provider == .acp {
            let path = try XCTUnwrap(env["RXCODE_TEST_DESIGN_ACP"])
            state.acpClients = [.init(id: "live", displayName: "Live ACP", launch: .binary(path: path, args: ["acp"], env: [:]), models: [])]
        }
        let model = AgentModel(provider: provider, id: modelID, displayName: modelID)
        let room = try savedDesignRoom(model: model, markdown: """
            Make a reading library with exactly three screens. Library has a favorites toggle, a button opening Book, and a button presenting Settings as a sheet.
            Book contains a chapter list. Settings contains a search field and Done. Keep the design small.
            """, designPlatform: .iOS)
        state.generateDesign(room: room, cwd: repo.path)
        await room.designTask?.value
        let first = try XCTUnwrap(room.designVersions.first, room.designError ?? "Generation did not publish")
        let firstMock = try XCTUnwrap(first.mock)
        XCTAssertEqual(firstMock.screens.count, 3)
        let screen = try XCTUnwrap(firstMock.screen(firstMock.startScreenID))
        let comment = DesignComment(planID: room.plan.id, versionID: first.id, screenID: screen.id, nodeID: screen.root.id,
                                    nodeLabel: screen.root.label, text: "Show the title Reading Shelf on this screen. Keep all three screens and their actions.")
        try state.addDesignComment(comment, room: room)
        state.reworkDesign(room: room, commentIDs: [comment.id], cwd: repo.path)
        await room.designTask?.value
        let second = try XCTUnwrap(room.designVersions.last, room.designError ?? "Rework did not publish")
        XCTAssertEqual(second.number, 2, room.designError ?? "")
        XCTAssertTrue(second.json.contains("Reading Shelf"))
        XCTAssertNotNil(second.mock?.screen(containing: comment.nodeID))
        try state.approveDesign(second.id, room: room)
        XCTAssertEqual(room.plan.approvedDesignVersionID, second.id)
    }
}
