import AppKit
import XCTest

extension InspectorSplitTests {
    func testLocalChangesPreviewsAmendFilesAndReportsStaging() throws {
        continueAfterFailure = false
        let project = FileManager.default.temporaryDirectory.appendingPathComponent("GitChanges-\(UUID())")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: project) }

        func git(_ arguments: [String]) throws {
            let process = Process()
            process.executableURL = gitExecutableURL
            process.currentDirectoryURL = project
            process.arguments = arguments
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, "git \(arguments.joined(separator: " "))")
        }

        try git(["init", "-q", "-b", "main"])
        try Data("original\n".utf8).write(to: project.appending(path: "original.txt"))
        try Data("pending.txt filter=hold-stage\n".utf8).write(to: project.appending(path: ".gitattributes"))
        try git(["add", "."])
        try git(["config", "user.name", "Test"])
        try git(["config", "user.email", "test@example.com"])
        try git(["config", "commit.gpgsign", "false"])
        try git(["commit", "-qm", "Original"])
        // Hold git add until the progress overlay is visible, with a timeout if the test stops.
        try git(["config", "filter.hold-stage.clean", "for i in 1 2 3 4 5 6 7 8 9 10; do test -f .git/hold-stage || break; sleep 1; done; cat"])

        let app = try launchInspector(project: project, width: 420)
        let openGit = app.buttons["sidebar-git-window"]
        XCTAssertTrue(openGit.waitForExistence(timeout: 10))
        openGit.click()
        let localChanges = app.staticTexts["Local Changes"].firstMatch
        XCTAssertTrue(localChanges.waitForExistence(timeout: 10))
        localChanges.click()
        let window = app.windows.containing(.checkBox, identifier: "Amend").firstMatch
        let amend = window.checkBoxes["Amend"]
        XCTAssertTrue(amend.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        amend.click()

        func row(_ id: String, in scope: XCUIElement) -> XCUIElement {
            scope.descendants(matching: .any).matching(identifier: id).firstMatch
        }
        let staged = row("git-staged-files", in: window)
        let unstaged = row("git-unstaged-files", in: window)
        XCTAssertTrue(row("git-commit-file-original.txt", in: staged).waitForExistence(timeout: 10))

        let gate = project.appending(path: ".git/hold-stage")
        try Data().write(to: gate)
        try Data("pending\n".utf8).write(to: project.appending(path: "pending.txt"))
        XCTAssertTrue(row("git-file-pending.txt", in: unstaged).waitForExistence(timeout: 10))
        window.buttons["Stage All"].click()
        XCTAssertTrue(window.staticTexts["Staging pending.txt…"].waitForExistence(timeout: 5))
        try FileManager.default.removeItem(at: gate)
        XCTAssertTrue(row("git-file-pending.txt", in: staged).waitForExistence(timeout: 10))
        XCTAssertTrue(row("git-file-pending.txt", in: unstaged).waitForNonExistence(timeout: 5))

        window.buttons["Unstage All"].click()
        XCTAssertTrue(row("git-file-pending.txt", in: unstaged).waitForExistence(timeout: 10))
        amend.click()
        XCTAssertTrue(row("git-commit-file-original.txt", in: window).waitForNonExistence(timeout: 5))

        window.buttons["Stage All"].click()
        XCTAssertTrue(row("git-file-pending.txt", in: staged).waitForExistence(timeout: 10))
        amend.click()
        let openAmend = window.buttons["Amend Commit…"]
        XCTAssertTrue(openAmend.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        openAmend.click()
        let sheet = window.sheets.firstMatch
        XCTAssertTrue(row("git-commit-file-original.txt", in: sheet).waitForExistence(timeout: 5))
        XCTAssertTrue(row("git-file-pending.txt", in: sheet).exists)
        let draft = try XCTUnwrap(sheet.textViews.firstMatch.value as? String)
        let modelPicker = sheet.popUpButtons["git-commit-model"]
        modelPicker.click()
        XCTAssertTrue(app.menuItems["GPT 5.4"].exists)
        app.menuItems["Haiku"].click()
        XCTAssertEqual(sheet.textViews.firstMatch.value as? String, draft)
        sheet.buttons["Cancel"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        openAmend.click()
        XCTAssertTrue(modelPicker.waitForExistence(timeout: 5))
        XCTAssertEqual(modelPicker.value as? String, "Haiku")
        modelPicker.click()
        app.menuItems["Settings Default"].click()
        sheet.buttons["Amend"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 10))
        try git(["cat-file", "-e", "HEAD:pending.txt"])
    }

    func testGitSelectAllUsesOnlyTheFocusedFilePane() throws {
        continueAfterFailure = false
        let project = FileManager.default.temporaryDirectory.appendingPathComponent("GitSelectAll-\(UUID())")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: project) }
        func git(_ arguments: [String]) throws {
            let process = Process()
            process.executableURL = gitExecutableURL
            process.currentDirectoryURL = project
            process.arguments = arguments
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
        try git(["init", "-q", "-b", "main"])
        try git(["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
                 "commit", "--allow-empty", "-qm", "Initial"])
        try git(["branch", "topic"])
        // Both lists must extend well beyond the viewport.
        let stagedPaths = (0..<128).map { "stage-\($0)" }
        let unstagedPaths = (0..<128).map { "unstage-\($0)" }
        for path in stagedPaths + unstagedPaths {
            try Data("changed\n".utf8).write(to: project.appending(path: path))
        }
        try git(["add"] + stagedPaths)

        let app = try launchInspector(project: project)
        let openGit = app.buttons["sidebar-git-window"]
        XCTAssertTrue(openGit.waitForExistence(timeout: 10))
        openGit.click()
        let topic = app.descendants(matching: .any).matching(identifier: "git-branch-topic").firstMatch
        XCTAssertTrue(topic.waitForExistence(timeout: 10))
        topic.click()
        app.typeKey("a", modifierFlags: .command)
        let window = app.windows.containing(.checkBox, identifier: "Amend").firstMatch
        XCTAssertTrue(window.buttons["Stage"].waitForExistence(timeout: 5))
        XCTAssertTrue(window.buttons["Unstage All"].exists)

        let staged = window.descendants(matching: .any).matching(identifier: "git-staged-files").firstMatch
        staged.scroll(byDeltaX: 0, deltaY: -5000)
        staged.descendants(matching: .any).matching(identifier: "git-file-stage-127").firstMatch.click()
        app.typeKey("a", modifierFlags: .command)
        XCTAssertTrue(window.buttons["Stage All"].waitForExistence(timeout: 5))
        let selected = NSPredicate(format: "selected == YES")
        XCTAssertEqual(staged.outlineRows.matching(selected).count, stagedPaths.count)
        let screenshot = XCTAttachment(screenshot: window.screenshot())
        screenshot.name = "Staged files selected after scrolling"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        window.buttons["Unstage"].click()
        XCTAssertTrue(window.staticTexts["No staged files"].waitForExistence(timeout: 10))

        let unstaged = window.descendants(matching: .any).matching(identifier: "git-unstaged-files").firstMatch
        unstaged.scroll(byDeltaX: 0, deltaY: -10000)
        unstaged.descendants(matching: .any).matching(identifier: "git-file-unstage-127").firstMatch.click()
        app.typeKey("a", modifierFlags: .command)
        XCTAssertEqual(unstaged.outlineRows.matching(selected).count, stagedPaths.count + unstagedPaths.count)
        window.buttons["Stage"].click()
        XCTAssertTrue(window.staticTexts["No unstaged files"].waitForExistence(timeout: 10))
    }

    func testGitShowsMainWorktreeOnlyFromLinkedWorktree() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "GitWorktreeNavigation-\(UUID())")
        let project = directory.appending(path: "Project")
        let linked = directory.appending(path: "Linked")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        for arguments in [
            ["init", "-q", "-b", "main"],
            ["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
             "commit", "--allow-empty", "-qm", "Initial"],
            ["worktree", "add", "-b", "linked", linked.path],
        ] {
            let process = Process()
            process.executableURL = gitExecutableURL
            process.currentDirectoryURL = project
            process.arguments = arguments
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }

        let app = try launchInspector(project: project)
        let openGit = app.buttons["sidebar-git-window"]
        XCTAssertTrue(openGit.waitForExistence(timeout: 10))
        openGit.click()

        func row(_ id: String) -> XCUIElement {
            app.descendants(matching: .any).matching(identifier: id).firstMatch
        }
        let mainRow = row("git-main-worktree")
        let linkedRow = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND identifier ENDSWITH %@", "git-worktree-", "/Linked"
        )).firstMatch
        XCTAssertTrue(linkedRow.waitForExistence(timeout: 10))
        XCTAssertFalse(mainRow.exists)

        linkedRow.doubleClick()
        XCTAssertTrue(mainRow.waitForExistence(timeout: 10))
        mainRow.doubleClick()
        XCTAssertTrue(mainRow.waitForNonExistence(timeout: 10))
        XCTAssertTrue(linkedRow.exists)
    }

    func testLocalChangesCanIgnoreAFolderAndAFile() throws {
        let project = FileManager.default.temporaryDirectory.appendingPathComponent("GitIgnore-\(UUID())")
        let folder = project.appendingPathComponent("Scratch")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: project) }

        for arguments in [
            ["init", "-q", "-b", "main"],
            ["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
             "commit", "--allow-empty", "-qm", "Initial"],
        ] {
            let process = Process()
            process.executableURL = gitExecutableURL
            process.currentDirectoryURL = project
            process.arguments = arguments
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
        try Data().write(to: folder.appendingPathComponent("cache.tmp"))
        try Data().write(to: project.appendingPathComponent("draft.txt"))

        let app = try launchInspector(project: project)
        let openGit = app.buttons["sidebar-git-window"]
        XCTAssertTrue(openGit.waitForExistence(timeout: 10))
        openGit.click()
        let localChanges = app.staticTexts["Local Changes"].firstMatch
        XCTAssertTrue(localChanges.waitForExistence(timeout: 10))
        localChanges.click()
        let window = app.windows.containing(.checkBox, identifier: "Amend").firstMatch
        let sheet = window.sheets.firstMatch
        let editor = sheet.textViews["git-ignore-patterns"]
        let save = sheet.buttons["git-ignore-save"]
        let ignore = project.appendingPathComponent(".gitignore")
        for (name, pattern, ignoredPath) in [("Scratch", "/Scratch/", "Scratch/cache.tmp"), ("draft.txt", "/draft.txt", "draft.txt")] {
            let row = window.staticTexts[name].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 10))
            row.rightClick()
            app.menuItems["Add to .gitignore…"].click()
            XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 10))
            XCTAssertTrue((editor.value as? String)?.contains(pattern) == true)
            save.click()
            XCTAssertTrue(sheet.staticTexts[ignoredPath].waitForExistence(timeout: 10))
            XCTAssertTrue(try String(contentsOf: ignore, encoding: .utf8).contains(pattern))
            let close = sheet.buttons["Close"]
            XCTAssertTrue(close.wait(for: \.isEnabled, toEqual: true, timeout: 10))
            close.click()
            XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        }
    }
}
