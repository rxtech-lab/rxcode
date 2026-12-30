import RxCodeCore
import RxCodeSync
import XCTest

final class MobileAgentPairedMacUITests: XCTestCase {
    @MainActor
    func testPairedRuntimesFromAgentsToolbar() throws {
        continueAfterFailure = false
        let local = AgentProfile(name: "Desk Agent")
        var fixtures = MockFixtures.standard()
        fixtures.agentHub = AgentHubSnapshot(agents: [.init(profile: local, modelLabel: "Codex")])
        let desk = MockRelayServer(fixtures: fixtures)
        try desk.start()
        defer { desk.stop() }

        // Seed a paired, offline Linux host in the launch argument domain for this run only.
        let hostID = String(repeating: "42", count: 32)
        let hosts = try JSONEncoder().encode([["id": hostID, "name": "ubuntu-01", "customName": "Build Server"]])
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", desk.relayURL,
            "-uitest-desktop-pubkey", desk.desktopPublicKeyHex,
            "-rxcode.executionMachines.v1", "<" + hosts.map { String(format: "%02x", $0) }.joined() + ">"]
        app.launch()

        let tab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        let directory = app.buttons[local.name].firstMatch
        XCTAssertTrue(directory.waitForExistence(timeout: 15))
        let menu = app.buttons["flowcy-remote-menu"].firstMatch
        menu.tap()
        let mac = app.buttons["Mock Desktop"].firstMatch
        XCTAssertTrue(mac.waitForExistence(timeout: 5))
        // A late relay update can rebuild the directory while the menu is open.
        desk.updateAgentHub(.init(agents: [.init(profile: local, modelLabel: "Claude")]))
        capture("Agents runtime menu", app: app)
        mac.tap()
        let workspace = app.buttons["workspace-mac-actions"].firstMatch
        XCTAssertTrue(workspace.waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["Syncing with Mac"].firstMatch.waitForNonExistence(timeout: 5))
        capture("Mac workspace from Agents", app: app)
        workspace.tap()
        app.buttons["Close Workspace"].firstMatch.tap()

        XCTAssertTrue(directory.waitForExistence(timeout: 5))
        menu.tap()
        app.buttons["Manage Paired Runtimes"].firstMatch.tap()
        let rename = app.buttons["rename-paired-runtime-\(hostID)"].firstMatch
        XCTAssertTrue(rename.waitForExistence(timeout: 5))
        XCTAssertEqual(rename.value as? String, "Build Server")
        capture("Paired runtimes", app: app)
        rename.tap()
        let field = app.textFields["Runtime name"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, "Build Server")
        XCTAssertFalse(app.buttons["Save"].firstMatch.isEnabled)
        field.typeText(" West")
        capture("Rename Linux runtime", app: app)
        app.buttons["Save"].firstMatch.tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        XCTAssertEqual(rename.value as? String, "Build Server West")
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Paired Runtimes"].waitForNonExistence(timeout: 5))
        menu.tap()
        let linux = app.buttons["select-paired-runtime-\(hostID)"].firstMatch
        XCTAssertTrue(linux.waitForExistence(timeout: 5))
        XCTAssertTrue(linux.label.contains("Build Server West"))
        desk.updateAgentHub(.init(agents: [.init(profile: local, modelLabel: "Codex")]))
        linux.tap()
        XCTAssertTrue(app.staticTexts["Runtime Unavailable"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["sync-retry"].isHittable)
        capture("Offline Linux workspace from Agents", app: app)
        app.buttons["close-connection-screen"].firstMatch.tap()
        XCTAssertTrue(directory.waitForExistence(timeout: 5))
    }

    @MainActor
    func testSelectingPairedMacFromAgentMoreOpensPairedWorkspace() throws {
        continueAfterFailure = false
        let first = AgentProfile(name: "Demo Desk Agent")
        let second = AgentProfile(name: "Demo Studio Agent")
        var firstFixtures = MockFixtures.standard()
        firstFixtures.agentHub = AgentHubSnapshot(agents: [.init(profile: first, modelLabel: "Codex")])

        let studioProject = Project(id: UUID(), name: "Studio Project", path: "/tmp/studio-project")
        let studioSession = SessionSummary(
            id: "sess-studio-1",
            projectId: studioProject.id,
            title: "Studio Thread One",
            updatedAt: Date(timeIntervalSince1970: 1_716_000_000),
            isPinned: false,
            isArchived: false
        )
        let secondFixtures = MockFixtures(
            projects: [studioProject],
            sessions: [studioSession],
            branchBriefings: [
                MobileBranchBriefing(
                    projectId: studioProject.id,
                    branch: "main",
                    briefing: "Briefing for Studio Project on main.",
                    updatedAt: Date(timeIntervalSince1970: 1_716_000_000)
                ),
            ],
            briefingPlans: [],
            briefingDocuments: [],
            threadSummaries: [
                MobileThreadSummary(
                    sessionId: studioSession.id,
                    projectId: studioProject.id,
                    branch: "main",
                    title: studioSession.title,
                    summary: "Summary of Studio Thread One.",
                    updatedAt: Date(timeIntervalSince1970: 1_716_000_000)
                ),
            ],
            messagesBySession: [:],
            agentHub: AgentHubSnapshot(agents: [.init(profile: second, modelLabel: "Codex")])
        )
        let desk = MockRelayServer(fixtures: firstFixtures)
        let studio = MockRelayServer(fixtures: secondFixtures, desktopKeyByte: 0x63)
        try desk.start()
        defer { desk.stop() }
        try studio.start()
        defer { studio.stop() }

        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", desk.relayURL,
            "-uitest-desktop-pubkey", desk.desktopPublicKeyHex,
            "-uitest-second-desktop-pubkey", studio.desktopPublicKeyHex,
            "-uitest-second-desktop-relay", studio.relayURL]
        app.launch()
        let agentTab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(agentTab.waitForExistence(timeout: 15))
        agentTab.tap()

        let deskAgent = app.buttons[first.name]
        XCTAssertTrue(deskAgent.waitForExistence(timeout: 15))
        deskAgent.tap()

        let actions = app.buttons["agent-actions-menu"]
        XCTAssertTrue(actions.waitForExistence(timeout: 20))
        actions.tap()
        let computers = app.buttons["agent-paired-macs"]
        XCTAssertTrue(computers.waitForExistence(timeout: 5))
        capture("rxcode-agent-more-paired-macs", app: app)
        computers.tap()

        let chooseMac = app.navigationBars["Paired Runtimes"]
        XCTAssertTrue(chooseMac.waitForExistence(timeout: 5))
        let studioMac = app.buttons["select-paired-mac-Studio Mac"]
        XCTAssertTrue(studioMac.exists)
        XCTAssertFalse(studioMac.isSelected)
        XCTAssertFalse(app.buttons["view-paired-mac-screen-Studio Mac"].exists)
        capture("rxcode-agent-paired-mac-picker", app: app)
        studioMac.tap()

        XCTAssertTrue(chooseMac.waitForNonExistence(timeout: 15))
        let workspaceActions = app.buttons["workspace-mac-actions"].firstMatch
        XCTAssertTrue(workspaceActions.waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["Studio Project"].firstMatch.waitForExistence(timeout: 15))
        capture("rxcode-agent-paired-workspace-after-switch", app: app)

        workspaceActions.tap()
        app.buttons["Close Workspace"].firstMatch.tap()
        let studioAgent = app.buttons[second.name]
        XCTAssertTrue(studioAgent.waitForExistence(timeout: 15))
        studioAgent.tap()
        XCTAssertTrue(actions.waitForExistence(timeout: 10))
        XCTAssertEqual(actions.value as? String, second.name)

        actions.tap()
        XCTAssertTrue(computers.waitForExistence(timeout: 5))
        computers.tap()
        XCTAssertTrue(chooseMac.waitForExistence(timeout: 5))
        XCTAssertTrue(studioMac.isSelected)
        studioMac.tap()

        XCTAssertTrue(chooseMac.waitForNonExistence(timeout: 15))
        XCTAssertTrue(workspaceActions.waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["Studio Project"].firstMatch.waitForExistence(timeout: 15))
    }

    @MainActor
    private func capture(_ name: String, app: XCUIApplication) {
        let item = XCTAttachment(screenshot: app.screenshot())
        item.name = name
        item.lifetime = .keepAlways
        add(item)
    }
}
