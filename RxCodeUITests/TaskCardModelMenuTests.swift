import XCTest

@MainActor
final class TaskCardModelMenuTests: XCTestCase {
    private let taskTitle = "Model Menu Task"
    private let details = "Original task details"

    private func openTaskBoard(readOnly: Bool = false, pairedRuntime: Bool = false) throws -> (XCUIApplication, String, URL) {
        continueAfterFailure = false
        let app = XCUIApplication()
        try XCTSkipIf(app.state != .notRunning, "Run against a separate test build while Flowcy is open.")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("TaskCardModelMenu-\(UUID())")
        let project = root.appendingPathComponent("Repository")
        let support = root.appendingPathComponent("AppSupport")
        let taskBoards = support.appendingPathComponent("task_board")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: taskBoards, withIntermediateDirectories: true)

        let projectId = UUID().uuidString
        let taskId = UUID().uuidString
        let projectName = "Model Menu Project"
        let boardURL = taskBoards.appendingPathComponent("\(projectId).json")
        try JSONSerialization.data(withJSONObject: [["id": projectId, "name": projectName, "path": project.path]])
            .write(to: support.appendingPathComponent("projects.json"))
        var board: [String: Any] = ["tasks": [[
            "id": taskId, "projectId": projectId, "title": taskTitle, "details": details, "status": "backlog",
            "agent": ["provider": "claudeCode", "model": "sonnet", "planMode": true]
        ]]]
        if readOnly {
            board["cloudSync"] = ["role": "member", "currentUserId": "unassigned-member"]
        }
        try JSONSerialization.data(withJSONObject: board).write(to: boardURL)

        addTeardownBlock { @MainActor in
            app.terminate()
            try? FileManager.default.removeItem(at: root)
        }
        app.launchArguments = [
            "-onboardingCompleted", "YES", "-showMenuBarExtra", "NO",
            "-UseAgentSDK", "YES", "-selectedEffort", "auto",
            "-ApplePersistenceIgnoreState", "YES", "-com.apple.TipKit.HideAllTips", "1",
            "-SUEnableAutomaticChecks", "NO",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ]
        if pairedRuntime {
            // Supply the paired machine only in the launch argument domain, without a live endpoint.
            let machines = Data(#"[{"id":"task-card-fixture","name":"Build Server"}]"#.utf8)
            let hex = machines.map { String(format: "%02x", $0) }.joined()
            app.launchArguments += ["-rxcode.executionMachines.v1", "<\(hex)>"]
        }
        app.launchEnvironment = ["RXCODE_APP_SUPPORT_DIR": support.path, "RXCODE_UNIT_TESTING": "1"]
        app.launch()

        let whatsNew = app.sheets.containing(.staticText, identifier: "New in Flowcy").firstMatch
        if whatsNew.waitForExistence(timeout: 5) {
            whatsNew.buttons["xmark"].click()
        }
        app.activate()
        let projectsTab = app.buttons["general-route-tasks"]
        XCTAssertTrue(projectsTab.waitForExistence(timeout: 30))
        projectsTab.click()

        let projectMenu = app.menuButtons.matching(identifier: "task-project-section-\(projectId)")
            .matching(NSPredicate(format: "title == %@", "More")).firstMatch
        XCTAssertTrue(projectMenu.waitForExistence(timeout: 10))
        projectMenu.click()
        app.menuItems["Open Project Board"].click()
        XCTAssertTrue(app.scrollViews["task-column-backlog"].waitForExistence(timeout: 10))
        return (app, taskId, boardURL)
    }

    func testClickingTaskTitleAndCardWhitespaceOpensTaskSheet() throws {
        let (app, _, _) = try openTaskBoard()
        let column = app.scrollViews["task-column-backlog"]
        let title = column.staticTexts[taskTitle].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        let sheet = app.sheets.firstMatch

        title.click()
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        XCTAssertEqual(sheet.textFields["task-form-title"].value as? String, taskTitle)
        sheet.buttons["Cancel"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))

        // Click empty space on the same row, clear of the footer controls.
        title.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
            .withOffset(CGVector(dx: column.frame.maxX - title.frame.minX - 28, dy: 0)).click()
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        XCTAssertEqual(sheet.textFields["task-form-title"].value as? String, taskTitle)
        XCTAssertTrue(sheet.buttons["Save"].isEnabled)
    }

    func testClickingReadOnlyTaskOpensDetailsWithoutEditing() throws {
        let (app, taskId, _) = try openTaskBoard(readOnly: true, pairedRuntime: true)
        let title = app.scrollViews["task-column-backlog"].staticTexts[taskTitle].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        XCTAssertFalse(app.menuButtons["task-card-runtime-\(taskId)"].exists)
        title.click()

        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        XCTAssertEqual(sheet.textFields["task-form-title"].value as? String, taskTitle)
        XCTAssertFalse(sheet.textFields["task-form-title"].isEnabled)
        XCTAssertFalse(sheet.buttons["Save"].exists)
        XCTAssertFalse(sheet.buttons["Delete"].exists)
        sheet.buttons["Done"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
    }

    func testRuntimeMenuOpensInTheHeaderWithoutOpeningTaskDetails() throws {
        let (app, taskId, _) = try openTaskBoard(pairedRuntime: true)
        let runtime = app.menuButtons["task-card-runtime-\(taskId)"]
        XCTAssertTrue(runtime.waitForExistence(timeout: 10))
        XCTAssertLessThanOrEqual(runtime.frame.maxY, app.staticTexts[taskTitle].firstMatch.frame.minY)
        runtime.click()
        XCTAssertTrue(app.menuItems["Build Server"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.menuItems["This Mac"].exists)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertFalse(app.sheets.firstMatch.exists)
        XCTAssertTrue(app.buttons["task-card-model-\(taskId)"].isHittable)
    }

    func testModelFooterOpensMenuAndAppliesSelection() throws {
        let (app, taskId, boardURL) = try openTaskBoard()
        let modelFooter = app.buttons["task-card-model-\(taskId)"]
        XCTAssertTrue(modelFooter.waitForExistence(timeout: 10))
        let codexModel = app.menuItems.matching(NSPredicate(format: "title BEGINSWITH[c] %@", "GPT")).firstMatch

        modelFooter.coordinate(withNormalizedOffset: CGVector(dx: 0.07, dy: 0.5)).click()
        XCTAssertTrue(codexModel.waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])

        let column = app.scrollViews["task-column-backlog"]
        XCTAssertTrue(column.exists)
        let footer = modelFooter.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
        footer.withOffset(CGVector(dx: column.frame.maxX - modelFooter.frame.minX - 20, dy: 0)).click()
        XCTAssertTrue(codexModel.waitForExistence(timeout: 5))
        codexModel.click()
        XCTAssertTrue(app.staticTexts["Task model updated"].waitForExistence(timeout: 5))
        XCTAssertTrue(modelFooter.label.hasPrefix("GPT"))

        let savedSelection = NSPredicate { _, _ in
            guard let data = try? Data(contentsOf: boardURL),
                  let board = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let task = (board["tasks"] as? [[String: Any]])?.first,
                  let agent = task["agent"] as? [String: Any] else { return false }
            return agent["provider"] as? String == "codex" && (agent["model"] as? String)?.hasPrefix("gpt-") == true
                && agent["planMode"] as? Bool == true && task["details"] as? String == self.details
        }
        wait(for: [XCTNSPredicateExpectation(predicate: savedSelection, object: nil)], timeout: 5)

        XCTAssertFalse(app.buttons["Save"].exists)
        app.staticTexts[taskTitle].firstMatch.click()
        XCTAssertTrue(app.buttons["Save"].waitForExistence(timeout: 5))
    }

    func testThinkingLevelCanBeCancelledSavedAndResetFromTheCard() throws {
        let (app, taskId, boardURL) = try openTaskBoard()
        let control = app.buttons["task-card-effort-\(taskId)"]
        XCTAssertTrue(control.waitForExistence(timeout: 15))
        let defaultTitle = try XCTUnwrap(control.value as? String)
        let sheet = app.sheets.firstMatch
        let save = sheet.buttons["Save"]

        func choose(_ title: String) {
            let option = sheet.radioButtons["Thinking Level, \(title)"]
            XCTAssertTrue(option.waitForExistence(timeout: 5))
            // The native radio indicator sits at the leading edge of the form row.
            option.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
                .withOffset(CGVector(dx: 8, dy: 0)).click()
            XCTAssertTrue(save.isEnabled)
        }

        control.click()
        choose("High")
        sheet.buttons["Cancel"].click()
        XCTAssertEqual(control.value as? String, defaultTitle)

        func expectSavedEffort(_ effort: String?) {
            let matches = NSPredicate { _, _ in
                guard let data = try? Data(contentsOf: boardURL),
                      let board = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let agent = (board["tasks"] as? [[String: Any]])?.first?["agent"] as? [String: Any]
                else { return false }
                return agent["effort"] as? String == effort && agent["model"] as? String == "sonnet"
                    && agent["planMode"] as? Bool == true
            }
            wait(for: [XCTNSPredicateExpectation(predicate: matches, object: nil)], timeout: 5)
        }
        expectSavedEffort(nil)

        control.click()
        choose("High")
        save.click()
        XCTAssertTrue(app.staticTexts["Thinking level updated"].waitForExistence(timeout: 5))
        XCTAssertEqual(control.value as? String, "High")
        expectSavedEffort("high")

        control.click()
        choose(defaultTitle)
        save.click()
        XCTAssertEqual(control.value as? String, defaultTitle)
        expectSavedEffort(nil)

        app.buttons["task-card-model-\(taskId)"].click()
        app.menuItems["Unassigned"].click()
        XCTAssertTrue(control.waitForNonExistence(timeout: 5))
    }
}
