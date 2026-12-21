import RxCodeCore
import RxCodeSync
import ImageIO
import XCTest

extension iPhoneNavigationUITests {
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
        r.tap(r.app.collectionViews["mobile-model-list"].buttons["Test Codex"], "Codex model")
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
}
