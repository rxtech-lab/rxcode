import RxCodeCore
import RxCodeSync
import ImageIO
import XCTest

/// iPhone navigation flows (UI test cases 1 & 3).
///
/// On iPhone the app uses a `TabView` with `NavigationStack` tabs, so each flow
/// pushes a detail screen and navigates back with the navigation-bar back button.
final class iPhoneNavigationUITests: XCTestCase {

    @MainActor
    func testProjectAndThreadGitHubActions() throws {
        let r = try UITestRunner.launch(.phone, on: self, additionalLaunchArguments: ["-uitest-github"]).robot
        let projectID = "A0000000-0000-0000-0000-000000000001"
        r.tap(r.projectsTab, "Projects tab")
        r.tap(r.app.buttons["project-row-\(projectID)"], "Project Alpha")
        r.tap(r.app.buttons["project-actions-\(projectID)"], "Project actions")
        r.assertExists(r.app.buttons["Open on GitHub"], "repository link")
        r.assertExists(r.app.buttons["Pull Requests"], "PR list without branch status")
        attachScreenshot(r.app, name: "Project GitHub actions")
        r.app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.85)).tap()

        r.tap(r.app.buttons["thread-row-sess-alpha-1"].firstMatch, "Alpha Thread One")
        r.assertMessagesShown()
        r.tap(r.app.buttons["Thread actions"], "Thread actions")
        r.assertExists(r.app.buttons["Open on GitHub"], "repository link")
        r.assertExists(r.app.buttons["Open PR #42"], "thread pull request")
        attachScreenshot(r.app, name: "Thread GitHub actions")
    }

    @MainActor
    func testComputerUseAndToolPermissionDecisionsReachTheMac() throws {
        let session = try UITestRunner.launch(.phone, on: self)
        let r = session.robot
        r.tap(r.projectsTab, "Projects tab")
        r.tap(r.app.buttons["project-row-A0000000-0000-0000-0000-000000000001"], "Project Alpha")
        r.tap(r.app.buttons["thread-row-sess-alpha-1"].firstMatch, "Alpha Thread One")
        r.assertExists(r.chatScreen, "chat screen")

        let alert = r.app.alerts["Confirm computer use"]
        let banner = r.app.buttons["Confirmation needed: Confirm computer use. Tap to review."]
        for confirmed in [true, false] {
            let prompt = PendingConfirmationPayload(
                id: UUID().uuidString, sessionID: "sess-alpha-1", projectID: nil,
                title: "Confirm computer use", message: "Allow the agent to control your Mac for the rest of this session?",
                confirmLabel: "Confirm for This Session", cancelLabel: "Reject", isDestructive: false
            )
            session.server.sendConfirmations([prompt])
            r.assertExists(alert, "computer-use confirmation")
            r.tap(alert.buttons[confirmed ? prompt.confirmLabel : prompt.cancelLabel], "permission decision")
            r.assertDisappears(banner, "resolved permission")
            XCTAssertEqual(session.server.confirmationDecision(for: prompt.id), confirmed)
        }

        let list = r.app.descendants(matching: .any)["chat-message-list"].firstMatch
        for (button, confirmed, always) in [
            ("permission-allow", true, false), ("permission-always-allow", true, true), ("permission-deny", false, false),
        ] {
            let prompt = PendingConfirmationPayload(
                id: UUID().uuidString, sessionID: "sess-alpha-1", projectID: nil,
                title: "Allow Bash?", message: "git push origin main", confirmLabel: "Allow", cancelLabel: "Deny",
                isDestructive: false,
                permission: PermissionDetailPayload(
                    toolName: "Bash", summary: "git push origin main",
                    inputJSON: "{\n  \"command\" : \"git push origin main\"\n}",
                    reviewNote: "Publishes commits to a remote.", alwaysAllowLabel: "Always allow this command"
                )
            )
            session.server.sendConfirmations([prompt])
            let action = list.buttons[button]
            r.assertExists(action, "permission card in the message list")
            XCTAssertFalse(r.app.alerts.firstMatch.exists)
            if button == "permission-allow" {
                attachScreenshot(r.app, name: "Permission card")
                r.tap(list.buttons["permission-details"], "request details")
                r.assertExists(r.app.navigationBars["Allow Bash?"], "full request")
                attachScreenshot(r.app, name: "Permission details")
                r.tap(r.app.buttons["Done"], "Done")
            }
            r.tap(action, button)
            r.assertDisappears(action, "resolved permission card")
            XCTAssertEqual(session.server.confirmationDecision(for: prompt.id), confirmed)
            XCTAssertEqual(session.server.alwaysAllowed(for: prompt.id), always)
        }
    }

    @MainActor
    func testPublishedDocumentAppearsBesideProjectBriefings() throws {
        let r = try UITestRunner.launch(.phone, on: self).robot

        r.tap(r.briefingTab, "Briefing tab")
        r.assertExists(r.anyBriefingCard, "project briefing card")
        r.assertExists(r.app.descendants(matching: .any)["briefing-day-header"].firstMatch, "timeline day header")
        attachScreenshot(r.app, name: "Briefing timeline")
        r.tap(r.anyBriefingDocumentCard, "published document briefing card")
        r.assertExists(r.briefingDocumentDetail, "published document detail")
    }

    @MainActor
    func testToolGroupsExpandAndShowFullLongParameters() throws {
        let session = try UITestRunner.launch(.phone, on: self, additionalLaunchArguments: ["-uitest-tool-activity"])
        let r = session.robot
        let app = session.app
        XCUIDevice.shared.orientation = .portrait
        r.tap(r.anyBriefingCard, "briefing card")
        r.tap(r.anyBriefingThreadRow, "briefing thread")
        let toggle = app.buttons["tool-activity-toggle"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 15))
        attachScreenshot(app, name: "Collapsed tool group")
        toggle.tap()
        let call = app.buttons["tool-activity-fixture-bash"]
        XCTAssertTrue(call.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Failed"].exists)
        XCTAssertLessThanOrEqual(call.frame.maxX, app.frame.maxX)
        attachScreenshot(app, name: "Expanded tool calls")
        call.tap()
        XCTAssertTrue(app.navigationBars["Tool Call"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "build")).firstMatch.waitForExistence(timeout: 5))
        let nextPage = app.buttons["Next page"]
        nextPage.tap()
        let output = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Build finished successfully.")).firstMatch
        XCTAssertTrue(output.waitForExistence(timeout: 5))
        nextPage.tap()
        let firstRecord = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Task 1:")).firstMatch
        XCTAssertTrue(firstRecord.waitForExistence(timeout: 5))
        XCTAssertTrue(firstRecord.isHittable, "JSON must draw on the first parameters page")
        attachScreenshot(app, name: "Visible first JSON parameters page")
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(firstRecord.waitForExistence(timeout: 5))
        XCTAssertTrue(firstRecord.isHittable)
        let pager = app.buttons["tool-detail-page-picker"]
        XCTAssertTrue(pager.exists && pager.isHittable)
        nextPage.tap()
        let nextRecord = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Task 9:")).firstMatch
        XCTAssertTrue(nextRecord.waitForExistence(timeout: 5))
        attachScreenshot(app, name: "Visible JSON parameters in landscape")
        pager.tap()
        app.buttons["Last Page"].tap()
        let end = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "END OF TOOL RESULT")).firstMatch
        for _ in 0..<8 {
            if end.exists && end.isHittable { break }
            app.scrollViews.firstMatch.swipeUp()
        }
        XCTAssertTrue(end.exists && end.isHittable, "The last page must be directly reachable")
        attachScreenshot(app, name: "Last JSON parameters page")
        XCUIDevice.shared.orientation = .portrait
        app.buttons["Done"].tap()
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.tap()
        XCTAssertFalse(call.exists)
    }

    @MainActor
    private func attachScreenshot(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    func testNewThreadAcceptsPhotoWithoutCaption() throws {
        let session = try UITestRunner.launch(.phone, on: self)
        let r = session.robot
        r.tap(r.projectsTab, "Projects")
        r.tap(r.anyProjectRow, "Project")
        r.tap(r.app.buttons["project-new-thread"], "New Thread")
        let send = r.app.buttons["new-thread-send"]
        r.assertExists(send, "Send")
        XCTAssertFalse(send.isEnabled)
        let preview = r.app.images["agent-attachment-preview"].firstMatch
        func selectPhoto() {
            r.tap(r.app.buttons["new-thread-attach-photos"], "Choose Photos")
            let photo = r.app.images.matching(NSPredicate(format: "label BEGINSWITH[c] 'Photo,' OR label BEGINSWITH[c] 'Screenshot,'")).firstMatch
            XCTAssertTrue(photo.waitForExistence(timeout: 35))
            photo.tap()
            let add = r.app.navigationBars["Photos"].buttons.matching(NSPredicate(format: "label BEGINSWITH[c] 'Add' OR label == 'Done'")).firstMatch
            r.tap(add, "Add photo")
            XCTAssertTrue(preview.waitForExistence(timeout: 60))
        }
        selectPhoto()
        XCTAssertTrue(send.isEnabled)
        attachScreenshot(r.app, name: "Photo in New Thread")
        r.tap(r.app.buttons["remove-attachment-preview"].firstMatch, "Remove photo")
        r.assertDisappears(preview, "Removed photo")
        XCTAssertFalse(send.isEnabled)
        selectPhoto()
        r.tap(send, "Send photo")
        r.assertExists(r.chatScreen, "Created thread")
        let request = try XCTUnwrap(session.server.latestNewSessionRequest)
        XCTAssertEqual(request.initialText, "")
        let images = session.server.newThreadPhotos
        XCTAssertEqual(images.count, 1)
        let bytes = try XCTUnwrap(images.first)
        let image = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
        XCTAssertNotNil(CGImageSourceCreateImageAtIndex(image, 0, nil))
    }

    @MainActor
    private func startBackupDebate() throws -> MobileAppRobot {
        let r = try UITestRunner.launch(.phone, on: self).robot
        r.tap(r.projectsTab, "Projects")
        r.tap(r.anyProjectRow, "Project")
        r.tap(r.app.buttons["project-new-thread"], "New Thread")
        let draft = r.app.descendants(matching: .any)["new-thread-input"].firstMatch
        r.tap(draft, "Thread prompt")
        draft.typeText("Plan backups")
        let planMode = r.app.buttons["Plan mode"]
        if !planMode.isHittable {
            draft.swipeUp()
        }
        XCTAssertTrue(r.waitForHittable(planMode, timeout: 5), "Plan mode should be reachable below the composer")
        planMode.tap()
        let goal = r.app.descendants(matching: .any)["debate-goal"].firstMatch
        r.assertExists(goal, "Planning request")
        XCTAssertEqual(goal.value as? String, "Plan backups")
        r.tap(r.app.buttons["Start Debate"], "Start Debate")
        r.assertExists(r.app.staticTexts["Draft from the Mac"], "Mac debate contribution")
        return r
    }

    @MainActor
    func testPlanSideChatKeepsDebateDraftAndReopensFromHistory() throws {
        let r = try startBackupDebate()
        let draft = r.app.textViews["chat-input"]
        let sideChat = r.app.buttons["debate-side-chat"]
        r.assertExists(sideChat, "Side Chat action")
        attachScreenshot(r.app, name: "Debate with side chat action")
        r.tap(r.app.buttons["v1 · Planner draft"], "Earlier version")
        r.assertExists(r.app.staticTexts["v1 · Planner draft"], "Selected plan version")
        r.tap(draft, "Debate composer")
        draft.typeText("Consider offline use")
        r.tap(sideChat, "Side Chat")
        let input = r.app.textViews["debate-side-chat-input"]
        r.assertExists(input, "Side chat composer")
        r.assertExists(r.app.staticTexts["v1 · Planner draft"], "Current plan version")
        attachScreenshot(r.app, name: "Plan side chat")
        let question = "When are files copied?"
        r.tap(input, "Ask about this plan")
        r.assertExists(r.app.keyboards.firstMatch, "Side chat keyboard")
        input.typeText(question)
        XCTAssertEqual(input.value as? String, question)
        r.tap(r.app.buttons["debate-side-chat-send"], "Send side question")
        let reply = r.app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "The plan schedules a nightly copy.")).firstMatch
        r.assertExists(reply, "Side chat reply")
        attachScreenshot(r.app, name: "Plan side chat reply")
        let done = r.app.buttons["debate-side-chat-done"]
        r.tap(done, "Close side chat")
        r.assertExists(draft, "Original debate composer")
        XCTAssertEqual(draft.value as? String, "Consider offline use")
        XCTAssertTrue(r.app.staticTexts["v1 · Planner draft"].exists)
        r.tap(r.app.buttons["Debate"], "Debate transcript")
        XCTAssertFalse(r.app.staticTexts[question].exists)
        XCTAssertFalse(reply.exists)
        r.tap(sideChat, "Reopen Side Chat")
        r.tap(r.app.buttons["debate-side-chat-history"], "Previous side chats")
        attachScreenshot(r.app, name: "Previous side chats")
        r.tap(r.app.buttons[question], "Previous conversation")
        r.assertExists(reply, "Reopened side chat reply")
    }

    @MainActor
    func testCreateDebateAndSendFollowUp() throws {
        let r = try startBackupDebate()
        let input = r.app.textViews["chat-input"]
        r.tap(input, "Debate composer")
        input.typeText("Consider offline use")
        r.navigateBack()
        let debate = r.app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "thread-row-", "Plan backups"
        )).firstMatch
        r.tap(debate, "Reopen debate")
        r.assertExists(input, "Reopened debate composer")
        XCTAssertEqual(input.value as? String, "Consider offline use")
        r.tap(r.app.buttons["Plan"], "Plan tab")
        let passage = r.app.descendants(matching: .any).matching(identifier: "debate-plan-passage").element(boundBy: 1)
        r.assertExists(passage, "Plan passage")
        passage.press(forDuration: 1.0)
        r.tap(r.app.buttons["Comment…"], "Comment on passage")
        let comment = r.app.descendants(matching: .any)["debate-comment-text"].firstMatch
        r.assertExists(comment, "Comment field")
        comment.typeText("Run hourly")
        r.tap(r.app.buttons["debate-add-comment"], "Add comment")
        r.assertExists(r.app.descendants(matching: .any)["debate-queued-comments"].firstMatch, "Queued comments pill")
        r.tap(r.app.buttons["send-button"], "Send message")
        r.assertExists(r.app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Consider offline use")).firstMatch,
                       "Saved user contribution")
        XCTAssertTrue(r.app.buttons["send-button"].waitForNonExistence(timeout: 8), "Sent draft should clear")
        r.navigateBack()
        r.assertExists(r.app.descendants(matching: .any)["thread-plan-label"].firstMatch, "Plan label on the thread row")
    }

    @MainActor
    func testImplementDebatePlanOpensImplementationThread() throws {
        let r = try UITestRunner.launch(.phone, on: self).robot
        r.tap(r.projectsTab, "Projects")
        r.tap(r.anyProjectRow, "Project")
        r.tap(r.app.buttons["project-new-thread"], "New Thread")
        let draft = r.app.descendants(matching: .any)["new-thread-input"].firstMatch
        r.tap(draft, "Thread prompt")
        draft.typeText("Plan backups for project files, with a nightly schedule and a restore checklist.")
        let planMode = r.app.buttons["Plan mode"]
        if !planMode.isHittable {
            draft.swipeUp()
        }
        XCTAssertTrue(r.waitForHittable(planMode, timeout: 5), "Plan mode should be reachable below the composer")
        planMode.tap()
        let goal = r.app.descendants(matching: .any)["debate-goal"].firstMatch
        r.assertExists(goal, "Planning request")
        r.tap(r.app.buttons["Start Debate"], "Start Debate")
        r.tap(r.app.buttons["debate-implement"], "Implement")
        r.assertExists(r.app.descendants(matching: .any)["debate-implement-model"].firstMatch, "Implementation model")
        r.tap(r.app.buttons["debate-implement-start"], "Start implementation")
        r.assertExists(r.app.descendants(matching: .any)["chat-screen"].firstMatch, "Implementation thread")

        r.navigateBack()
        let debate = r.app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "thread-row-", "Plan backups"
        )).firstMatch
        r.tap(debate, "Reopen approved debate")
        let implementation = r.app.buttons["debate-open-implementation"]
        r.assertExists(implementation, "Open Implementation")
        XCTAssertTrue(implementation.label.contains("Plan approved"))
        attachScreenshot(r.app, name: "Approved plan implementation footer")
        r.tap(implementation, "Open Implementation")
        r.assertExists(r.chatScreen, "Reopened implementation thread")
    }

    @MainActor
    func testSyncedCodingPlanShowsVersionAndImplementationState() throws {
        let r = try UITestRunner.launch(.phone, on: self, includePlan: true).robot
        r.tap(r.briefingTab, "Briefing")
        let card = r.app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "briefing-card-A0000000-0000-0000-0000-000000000001"))
            .firstMatch
        r.tap(card, "Project Alpha briefing")
        let row = r.app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "Plugin discovery plan")).firstMatch
        r.tap(row, "Coding plan")
        r.assertExists(r.app.staticTexts["Plugin discovery plan"], "plan title")
        r.assertExists(r.app.staticTexts["Implementation, Unimplemented"], "implementation status")
        r.assertExists(r.app.staticTexts["Plan, Ready"], "planning status")
        r.assertExists(r.app.staticTexts["Version, v3 · Plugin manifest"], "current version")
        r.assertExists(r.app.staticTexts["Discover installed plugins"], "planned feature")
        r.assertExists(r.app.staticTexts["Implementation has not started."], "implementation evidence")
    }

    /// Case 1: Briefing tab → briefing detail → thread → messages → back →
    /// briefing detail is shown again.
    @MainActor
    func testBriefingFlowReturnsToDetailAfterBack() throws {
        let r = try UITestRunner.launch(.phone, on: self).robot

        r.tap(r.briefingTab, "Briefing tab")
        r.tap(r.anyBriefingCard, "a briefing card")
        r.assertExists(r.briefingDetailScreen, "briefing detail screen")

        r.tap(r.anyBriefingThreadRow, "a thread row in the briefing detail")
        r.assertMessagesShown()

        r.navigateBack()
        r.assertExists(r.briefingDetailScreen, "briefing detail screen after back")
        r.assertDisappears(r.chatScreen, "chat screen after navigating back")
    }

    /// Briefing tab → briefing detail → New Thread → compose → send → chat for
    /// the new thread is shown and remains shown after the desktop snapshot
    /// settles (the empty-chat-after-creation regression).
    @MainActor
    func testNewThreadFromBriefingDetailOpensChat() throws {
        let r = try UITestRunner.launch(.phone, on: self).robot

        r.tap(r.briefingTab, "Briefing tab")
        r.tap(r.anyBriefingCard, "a briefing card")
        r.assertExists(r.briefingDetailScreen, "briefing detail screen")

        r.tap(r.briefingDetailNewThreadButton, "new thread button in briefing detail")
        r.createNewThread(with: "Help me investigate the empty chat bug.")

        // The chat screen for the freshly-created thread must appear and
        // remain populated — i.e. the briefing navigation stack should hold
        // it, not get reset by the snapshot-driven `activeSessionID` change.
        r.assertMessagesShown()
        // Sustain the assertion a bit so a delayed snapshot can't pop us off.
        Thread.sleep(forTimeInterval: 2.0)
        r.assertExists(r.chatScreen, "chat screen remains after snapshot settles")
        r.assertMessagesShown()
    }

    @MainActor
    func testChatModelThinkingAndUsage() throws {
        let claude = AgentModel(provider: .claudeCode, id: "sonnet", displayName: "Sonnet")
        let codex = AgentModel(provider: .codex, id: "gpt-5.4", displayName: "GPT-5.4")
        let gemini = AgentModel(provider: .acp, id: "agy::gemini", displayName: "Gemini Pro")
        let settings = MobileSettingsSnapshot(
            selectedAgentProvider: .claudeCode, selectedModel: claude.id, selectedACPClientId: "",
            selectedEffort: "medium", permissionMode: .default, summarizationProvider: "",
            summarizationProviderDisplayName: "", openAISummarizationEndpoint: "", openAISummarizationModel: "",
            notificationsEnabled: true, focusMode: false, autoArchiveEnabled: false, archiveRetentionDays: 7,
            autoPreviewSettings: .init(), availableEfforts: ["low", "medium", "high", "max"],
            reasoningLevelsByModel: [claude.key: .levels(["low", "medium", "high"]),
                                     codex.key: .levels(["low", "medium", "high", "max"]),
                                     gemini.key: .levels(["low", "high"])],
            availableModels: [claude, codex, gemini],
            modelSections: [.init(id: "claudeCode", title: "Claude Code", provider: .claudeCode, models: [claude]),
                            .init(id: "codex", title: "Codex", provider: .codex, models: [codex]),
                            .init(id: "acp:agy", title: "Google Antigravity", provider: .acp, models: [gemini])]
        )
        let session = try UITestRunner.launch(.phone, on: self, settings: settings)
        let r = session.robot
        let id = "sess-alpha-2"
        session.server.setThreadEdits([
            SyncFileEdit(path: "App.swift", name: "App.swift", containsWrite: false,
                         hunks: [.init(oldString: "let count = 1", newString: "let count = 2")])
        ], for: id)
        r.tap(r.projectsTab, "Projects tab")
        r.tap(r.app.buttons["project-row-A0000000-0000-0000-0000-000000000001"], "Project Alpha")
        r.tap(r.app.buttons["thread-row-\(id)"].firstMatch, "Alpha Thread Two")
        r.assertMessagesShown()
        let controls = r.app.buttons["chat-model-controls"]
        let banner = r.app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Tap to view the diff")).firstMatch
        r.assertExists(banner, "thread changes banner")
        r.assertExists(controls, "chat model and usage")
        XCTAssertLessThanOrEqual(controls.frame.maxY, banner.frame.minY)
        r.tap(controls, "open chat model")
        let choose = r.app.buttons["chat-choose-model"]
        r.tap(choose, "choose model")
        r.assertExists(r.app.buttons["Gemini Pro"], "ACP model")
        captureModelScreen("Model picker")
        r.tap(r.app.buttons["GPT-5.4"], "Codex model")
        let slider = r.app.sliders["composer-effort-slider"]
        r.assertExists(slider, "thinking slider")
        slider.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)).tap()
        XCTAssertTrue(r.app.buttons["chat-model-done"].isEnabled)
        for title in ["Claude Code", "Codex", "Antigravity"] {
            r.assertExists(r.app.staticTexts[title].firstMatch, title)
        }
        captureModelScreen("Model and usage")
        r.tap(r.app.buttons["chat-model-done"], "save chat model")
        r.assertExists(controls, "updated chat")
        XCTAssertEqual(session.server.chatSelection(in: id), .init(provider: .codex, model: codex.id, effort: "max"))
        XCTAssertTrue(controls.label.contains("GPT-5.4"))
        captureModelScreen("Chat composer")
        r.tap(controls, "reopen chat model")
        r.tap(r.app.buttons["composer-effort-reset"], "reset thinking")
        r.tap(r.app.buttons["chat-model-done"], "save default")
        r.assertExists(controls, "chat after reset")
        XCTAssertEqual(session.server.chatSelection(in: id), .init(provider: .codex, model: codex.id))

        r.tap(controls, "change provider")
        r.tap(choose, "choose ACP client")
        r.tap(r.app.buttons["Gemini Pro"], "Antigravity model")
        r.assertExists(slider, "Antigravity thinking slider")
        slider.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        r.tap(r.app.buttons["chat-model-done"], "save Antigravity model")
        r.assertExists(controls, "chat after changing providers")
        XCTAssertEqual(session.server.chatSelection(in: id), .init(provider: .acp, model: gemini.id, effort: "high"))
    }

    @MainActor
    private func captureModelScreen(_ title: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = title
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    func testNewThreadRemembersModelAndThinkingLevel() throws {
        let model = AgentModel(provider: .codex, id: "test-codex", displayName: "Test Codex")
        let settings = MobileSettingsSnapshot(
            selectedAgentProvider: .claudeCode, selectedModel: "test-claude", selectedACPClientId: "",
            selectedEffort: "low", permissionMode: .default, summarizationProvider: "",
            summarizationProviderDisplayName: "", openAISummarizationEndpoint: "", openAISummarizationModel: "",
            notificationsEnabled: true, focusMode: false, autoArchiveEnabled: false, archiveRetentionDays: 7,
            autoPreviewSettings: .init(), availableEfforts: ["low", "high"],
            reasoningLevelsByModel: [model.key: .levels(["low", "high"])],
            availableModels: [.init(provider: .claudeCode, id: "test-claude", displayName: "Test Claude"), model]
        )
        let session = try UITestRunner.launch(.phone, on: self, settings: settings)
        let r = session.robot
        r.tap(r.briefingTab, "Briefing")
        r.tap(r.anyBriefingCard, "project briefing")
        r.tap(r.briefingDetailNewThreadButton, "new thread")

        let modelPicker = r.app.buttons["new-thread-model-picker"]
        let thinkingLevel = r.app.buttons["new-thread-thinking-level"]
        // The system shows a QuickPath tutorial on first keyboard use.
        let tutorial = r.app.buttons["Continue"].firstMatch
        if tutorial.waitForExistence(timeout: 2), tutorial.isHittable { tutorial.tap() }
        // Drag the sheet header, outside the text editor and the system keyboard.
        let hint = r.app.staticTexts["Describe a task, paste a snippet, or ask a question."]
        hint.swipeUp()
        r.tap(modelPicker, "model picker")
        r.tap(r.app.buttons["Test Codex"], "Codex model")
        r.tap(thinkingLevel, "thinking level")
        let slider = r.app.sliders["composer-effort-slider"]
        r.assertExists(slider, "thinking slider")
        slider.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        captureModelScreen("New thread thinking")
        r.tap(r.app.buttons["thinking-done"], "save thinking level")
        r.tap(r.app.navigationBars["New Thread"].buttons["Cancel"], "close new thread")

        r.tap(r.briefingDetailNewThreadButton, "reopen new thread")
        XCTAssertTrue(modelPicker.waitForExistence(timeout: 5))
        XCTAssertTrue(modelPicker.label.contains("Test Codex"))
        XCTAssertTrue(thinkingLevel.label.contains("High"))
        r.createNewThread(with: "Use the saved model and thinking level.")
        r.assertMessagesShown()
        let request = try XCTUnwrap(session.server.latestNewSessionRequest)
        XCTAssertEqual(request.selectedAgentProvider, .codex)
        XCTAssertEqual(request.selectedModel, model.id)
        XCTAssertEqual(request.selectedEffort, "high")
    }

    /// Case 3: Projects tab → project → thread list → thread → messages → back →
    /// thread list is shown again.
    @MainActor
    func testProjectsFlowReturnsToThreadListAfterBack() throws {
        let r = try UITestRunner.launch(.phone, on: self).robot

        r.tap(r.projectsTab, "Projects tab")
        r.tap(r.anyProjectRow, "a project row")
        r.assertExists(r.threadListScreen, "thread list screen")

        r.tap(r.anyThreadRow, "a thread row")
        r.assertMessagesShown()

        r.navigateBack()
        r.assertExists(r.threadListScreen, "thread list screen after back")
        r.assertDisappears(r.chatScreen, "chat screen after navigating back")
    }

    /// Sideways and diagonal thumb movement across a row must not open it, while
    /// a tap with ordinary finger wobble still does.
    @MainActor
    func testDraggingAcrossRowsDoesNotOpenThem() throws {
        let r = try UITestRunner.launch(.phone, on: self).robot
        r.tap(r.projectsTab, "Projects tab")

        assertDragsOnlyOpenOnWobble(row: r.anyProjectRow, opened: r.threadListScreen, r)
        r.tap(r.anyProjectRow, "a project row")
        r.assertExists(r.threadListScreen, "thread list screen")
        assertDragsOnlyOpenOnWobble(row: r.anyThreadRow, opened: r.chatScreen, r) {
            // A rightward drag can invoke the system's full-screen back gesture.
            // Restore the thread list only after verifying that exact destination.
            r.assertExists(r.anyProjectRow, "Projects after the system back gesture")
            r.tap(r.anyProjectRow, "project after the system back gesture")
            r.assertExists(r.threadListScreen, "restored thread list")
        }
    }

    @MainActor
    private func assertDragsOnlyOpenOnWobble(
        row: XCUIElement,
        opened: XCUIElement,
        _ r: MobileAppRobot,
        restoreAfterBackGesture: (() -> Void)? = nil
    ) {
        let drags: [(CGVector, XCUIGestureVelocity)] = [
            (CGVector(dx: 16, dy: 0), .slow),
            (CGVector(dx: 120, dy: 0), .fast),
            (CGVector(dx: -40, dy: 0), .slow),
            (CGVector(dx: 24, dy: -24), .slow),
            (CGVector(dx: 0, dy: -40), .slow),
        ]
        for (offset, velocity) in drags {
            drag(row, by: offset, velocity: velocity, r)
            XCTAssertFalse(opened.exists, "A drag of \(offset) must not open the row")
            if offset.dx > 0, !row.exists, let restoreAfterBackGesture {
                restoreAfterBackGesture()
            }
            r.assertExists(row, "row remains available for the next gesture")
        }
        drag(row, by: CGVector(dx: 4, dy: 0), velocity: .slow, r)
        r.assertExists(opened, "row opened by a tap with slight wobble")
        r.navigateBack()
        r.assertDisappears(opened, "opened screen after navigating back")
    }

    @MainActor
    private func drag(_ row: XCUIElement, by offset: CGVector, velocity: XCUIGestureVelocity, _ r: MobileAppRobot) {
        XCTAssertTrue(row.waitForExistence(timeout: r.timeout))
        r.waitForHittable(row, timeout: 5)
        let start = row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(offset), withVelocity: velocity, thenHoldForDuration: 0)
    }

    /// Open Duo: threads and chat side by side, with a collapsible sidebar.
    @MainActor
    func testOpenDuoShowsThreadsBesideChatWithCollapsibleSidebar() throws {
        let session = try UITestRunner.launch(.phone, on: self)
        let r = session.robot
        let app = session.app
        try XCTSkipUnless(app.frame.width >= 600, "Open iPhone Duo only: unfold the simulator to run this.")

        // Open Duo may draw its tabs as a side rail, outside `app.tabBars`.
        r.tap(app.buttons["Projects"].firstMatch, "Projects tab")
        r.tap(r.anyProjectRow, "a project row")
        r.assertExists(r.threadListScreen, "thread list screen")
        XCTAssertTrue(app.staticTexts["Select a Thread"].waitForExistence(timeout: 5))
        attachScreenshot(app, name: "Duo threads with empty detail")
        // The side tab rail's safe area must not squeeze the sidebar's rows.
        XCTAssertEqual(r.anyThreadRow.frame.width, r.threadListScreen.frame.width - 32, accuracy: 1)

        let threadRow = r.anyThreadRow
        r.tap(threadRow, "a thread row")
        r.assertMessagesShown()
        attachScreenshot(app, name: "Duo threads beside chat")
        XCTAssertTrue(threadRow.isHittable, "The thread list stays beside the chat")
        XCTAssertLessThanOrEqual(threadRow.frame.maxX, r.chatScreen.frame.minX)

        let toggle = app.buttons["duo-sidebar-toggle"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        let expandedWidth = r.chatScreen.frame.width
        toggle.tap()
        r.assertDisappears(threadRow, "thread list after collapsing the sidebar")
        r.assertMessagesShown()
        XCTAssertGreaterThan(r.chatScreen.frame.width, expandedWidth, "The chat takes over the sidebar's space")
        attachScreenshot(app, name: "Duo sidebar collapsed")

        toggle.tap()
        r.assertExists(threadRow, "thread list after expanding the sidebar")
        XCTAssertTrue(r.waitForHittable(threadRow, timeout: 5), "Expanding restores the sidebar")
        r.assertMessagesShown()
    }
}
