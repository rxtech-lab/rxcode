import RxCodeCore
import RxCodeSync
import XCTest

extension FlowcyProductionUITests {
    @MainActor
    func testCreateRenameAndDeleteCloudGroup() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy"]
        app.launch()
        let agent = app.buttons["Agent"].firstMatch
        XCTAssertTrue(agent.waitForExistence(timeout: 15))
        agent.tap()
        let create = app.buttons["New Group Chat"]
        XCTAssertTrue(create.waitForExistence(timeout: 10))
        create.tap()
        let name = app.textFields["Group name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText("Launch Team")
        let member = app.switches["new-cloud-group-agent-nova"].firstMatch
        let toggle = member.switches.firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.tap()
        let createGroup = app.buttons["Create"]
        XCTAssertTrue(createGroup.isEnabled)
        createGroup.tap()

        let actions = app.buttons["flowcy-group-actions"]
        XCTAssertTrue(actions.waitForExistence(timeout: 5))
        actions.tap()
        app.buttons["Rename Group…"].tap()
        let rename = app.textFields["cloud-group-rename-name"]
        let save = app.buttons["cloud-group-rename-save"]
        XCTAssertTrue(rename.waitForExistence(timeout: 5))
        XCTAssertEqual(rename.value as? String, "Launch Team")
        XCTAssertFalse(save.isEnabled)
        capture("iPhone Rename Group")
        rename.tap()
        rename.typeText(" Review")
        save.tap()
        XCTAssertTrue(app.navigationBars["Launch Team Review"].waitForExistence(timeout: 5))

        actions.tap()
        app.buttons["Delete Group…"].tap()
        let delete = app.buttons["Delete Group"]
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        capture("iPhone Delete Group Confirmation")
        delete.tap()
        XCTAssertTrue(app.buttons["flowcy-cloud-group-cloud-group-studio"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["flowcy-cloud-group-cloud-group-created"].exists)
    }

    @MainActor
    func testAgentChatRestoresAfterRelaunchAndBackClearsSelection() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let arguments = ["-uitest-cloud", "-uitest-flowcy"]
        app.launchArguments = arguments
        app.launch()
        let tab = app.buttons["Agent"].firstMatch
        let direct = app.buttons["cloud-agent-nova"]
        let composer = app.textViews["flowcy-agent-composer"]
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        XCTAssertTrue(direct.waitForExistence(timeout: 10))
        direct.tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5))

        app.terminate()
        app.launchArguments = arguments + ["-uitest-restore-agent-chat"]
        app.launch()
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["agent-actions-menu"].waitForExistence(timeout: 5))
        capture("Restored Nova Chat")

        app.buttons["assistant-picker"].tap()
        XCTAssertTrue(direct.waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        XCTAssertTrue(direct.waitForExistence(timeout: 5))
        XCTAssertFalse(composer.exists)
    }

    @MainActor
    func testAgentRestoresGroupChatAndFallsBackWhenGroupIsGone() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let arguments = ["-uitest-cloud", "-uitest-flowcy"]
        app.launchArguments = arguments
        app.launch()
        let tab = app.buttons["Agent"].firstMatch
        let group = app.buttons["flowcy-cloud-group-cloud-group-studio"]
        let title = app.navigationBars["Studio Planning"]
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        XCTAssertTrue(group.waitForExistence(timeout: 10))
        group.tap()
        XCTAssertTrue(title.waitForExistence(timeout: 5))

        app.terminate()
        app.launchArguments = arguments + ["-uitest-restore-agent-chat"]
        app.launch()
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        capture("Restored Studio Planning Chat")

        app.terminate()
        app.launchArguments += ["-uitest-hide-cloud-groups"]
        app.launch()
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        XCTAssertTrue(app.buttons["cloud-agent-nova"].waitForExistence(timeout: 10))
        XCTAssertTrue(group.waitForNonExistence(timeout: 10))
        XCTAssertFalse(title.exists)
    }

    @MainActor
    func testCloudGroupMentionsWithoutPairedDesktop() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy"]
        app.launchEnvironment["RXCODE_CLOUD_UI_TEST_CACHE_ID"] = UUID().uuidString
        app.launch()
        let agent = app.buttons["Agent"].firstMatch
        XCTAssertTrue(agent.waitForExistence(timeout: 15))
        agent.tap()
        let group = app.buttons["flowcy-cloud-group-cloud-group-studio"]
        XCTAssertTrue(group.waitForExistence(timeout: 10))
        group.tap()
        let composer = app.textViews["flowcy-agent-composer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))

        composer.tap()
        composer.typeText("@")
        let nova = app.buttons["Nova"]
        XCTAssertTrue(nova.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Sage"].exists)
        XCTAssertFalse(app.navigationBars["Mention Agent"].exists)
        XCTAssertTrue(composer.isHittable)
        capture("Group Agent Suggestions")
        nova.tap()
        XCTAssertTrue(app.buttons["flowcy-agent-send"].waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "@nova ")
        XCTAssertFalse(app.buttons["Mention Agent"].exists)
        composer.typeText("@sa")
        XCTAssertTrue(nova.waitForNonExistence(timeout: 5))
        let sage = app.buttons["Sage"]
        XCTAssertTrue(sage.waitForExistence(timeout: 5))
        sage.tap()
        XCTAssertTrue(sage.waitForNonExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "@nova @sage ")
        composer.typeText("@cl")
        let project = app.buttons["mention-project:quick-search-project"]
        XCTAssertTrue(project.waitForExistence(timeout: 5))
        capture("Group Project Suggestions")
        project.tap()
        XCTAssertTrue(project.waitForNonExistence(timeout: 5))
        composer.typeText("review")
        XCTAssertEqual(composer.value as? String, "@nova @sage @Cloud Workspace review")
        capture("Group Mention Chips")

        app.terminate()
        app.launch()
        XCTAssertTrue(agent.waitForExistence(timeout: 15))
        agent.tap()
        let direct = app.buttons["cloud-agent-nova"]
        XCTAssertTrue(direct.waitForExistence(timeout: 10))
        direct.tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.tap()
        composer.typeText("@")
        let member = app.buttons["mention-agent:nova"]
        XCTAssertTrue(member.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["mention-agent:sage"].exists)
        XCTAssertTrue(project.waitForExistence(timeout: 5))
        capture("Direct Mention Suggestions")
        member.tap()
        composer.typeText("@cl")
        XCTAssertTrue(project.waitForExistence(timeout: 5))
        project.tap()
        XCTAssertTrue(project.waitForNonExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "@nova @Cloud Workspace ")
        capture("Direct Mention Chips")
        composer.typeText("status?")
        app.buttons["flowcy-agent-send"].tap()
        let sent = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "@nova @Cloud Workspace status?")
        ).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 5))
        capture("Direct Sent Mention Chips")
    }
}
