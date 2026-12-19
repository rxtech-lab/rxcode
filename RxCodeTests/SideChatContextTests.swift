import AppKit
import RxCodeChatKit
import RxCodeCore
import SwiftUI
import XCTest
@testable import RxCode

@MainActor
final class SideChatContextTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)

    func testFirstQuestionSharesTheWholeMainConversation() throws {
        let main = [
            ChatMessage(role: .user, content: "Add a login page", timestamp: start),
            ChatMessage(role: .assistant, content: "Done, see LoginView.swift", timestamp: start + 10),
        ]
        let prompt = try XCTUnwrap(SideChatContext.prompt(parentTitle: "Login", parentMessages: main, sideChatMessages: []))
        XCTAssertTrue(prompt.contains("\"Login\""))
        XCTAssertTrue(prompt.contains("User: Add a login page"))
        XCTAssertTrue(prompt.contains("Assistant: Done, see LoginView.swift"))
    }

    func testLaterQuestionsShareOnlyNewMainMessages() throws {
        let main = [
            ChatMessage(role: .user, content: "Old question", timestamp: start),
            ChatMessage(role: .assistant, content: "Newer answer", timestamp: start + 30),
        ]
        let side = [ChatMessage(role: .user, content: "What changed?", timestamp: start + 20)]
        let prompt = try XCTUnwrap(SideChatContext.prompt(parentTitle: nil, parentMessages: main, sideChatMessages: side))
        XCTAssertFalse(prompt.contains("Old question"))
        XCTAssertTrue(prompt.contains("Assistant: Newer answer"))

        let caughtUp = [ChatMessage(role: .user, content: "And now?", timestamp: start + 40)]
        XCTAssertNil(SideChatContext.prompt(parentTitle: nil, parentMessages: main, sideChatMessages: caughtUp))
    }

    func testLongConversationsKeepTheMostRecentMessages() throws {
        let long = String(repeating: "a", count: SideChatContext.messageCharacterLimit * 2)
        let main = (0..<40).map { ChatMessage(role: .assistant, content: "\($0) \(long)", timestamp: start + Double($0)) }
        let prompt = try XCTUnwrap(SideChatContext.prompt(parentTitle: nil, parentMessages: main, sideChatMessages: []))
        XCTAssertLessThan(prompt.count, SideChatContext.totalCharacterLimit + 1_000)
        XCTAssertTrue(prompt.contains("Assistant: 39 "))
        XCTAssertFalse(prompt.contains("Assistant: 0 "))
        XCTAssertTrue(prompt.contains("earlier messages omitted"))
    }

    func testSelectionAttachmentQuotesTheTranscript() {
        let selection = Attachment.selection("What can I help with?")
        XCTAssertEqual(selection.name, Attachment.selectionName)
        XCTAssertEqual(selection.promptContext, "[Selected text from the conversation:\nWhat can I help with?\n]")
    }

    func testPlanContextTracksDraftEditsAndExplicitVersionWithoutChangingDebate() throws {
        let planner = AgentModel(provider: .codex, id: "planner", displayName: "Planner")
        let room = CodingPlanRoom(CodingPlan(id: UUID(), goal: "Keep backups", source: "",
                                            configuration: .init(planner: planner, reviewers: [])))
        func prompt(_ id: UUID? = nil) -> String { SideChatContext.planPrompt(room: room, versions: [id]) }
        XCTAssertTrue(prompt().contains("Keep backups"))
        room.runID = UUID()
        room.liveTurn.text = "On air: Preparing choices.\nWrite a temporary file."
        XCTAssertTrue(prompt().contains("Write a temporary file."))
        XCTAssertFalse(prompt().contains("Preparing choices."))
        room.plan.finish(.draft, text: "Save the files.")
        let first = try XCTUnwrap(room.plan.versions.first)
        room.liveTurn.text = "Keep an extra copy."
        XCTAssertTrue(prompt().contains("Keep an extra copy."))
        XCTAssertFalse(prompt(first.id).contains("extra copy"))
        room.plan.finish(.reconcile, text: "Save one copy.")
        room.plan.nextStep = .reply
        room.liveTurn.text = "```suggestion\nSave one copy.\n---\nSave two copies.\n```"
        let revision = room.revision
        XCTAssertTrue(prompt().contains("Save two copies."))
        XCTAssertFalse(prompt().contains("```suggestion"))
        XCTAssertTrue(prompt(first.id).contains("Save the files."))
        XCTAssertEqual(room.revision, revision)
        room.stop()
        XCTAssertTrue(prompt().contains("Save one copy."))
        room.plan.approvedVersionID = first.id
        XCTAssertTrue(prompt().contains("Save the files."))
    }
}

extension CodingPlanTests {
    func testPlanSelectionOpensSeparateInspectorChat() async throws {
        let state = try XCTUnwrap(self.state)
        let window = try XCTUnwrap(self.window)
        let model = try XCTUnwrap(state.codingModelSections.flatMap(\.models).first { $0.provider == .acp })
        let speaker = backend(.acp)
        let selection = "Keep the five most recent backups."
        let plan = """
        ## Settings backups

        Save a local copy before importing new settings.

        ### Retention

        \(selection) Delete older copies only after the new backup is saved.

        ### Recovery

        - Validate the imported file before replacing settings.
        - Restore the previous settings if validation fails.
        - Reopen the app and check that the settings persist.
        """
        await answer("On air: Save a backup before each import.\nSave a local copy before importing new settings.", using: speaker)
        await answer("On air: Keep a short history and verify recovery.\n" + plan, using: speaker)
        let parent = try await state.startCodingPlan(goal: "Make settings imports recoverable.", source: "",
            configuration: .init(planner: model, reviewers: []), project: project,
            worktreePath: nil, worktreeBranch: nil, in: window)
        let room = try XCTUnwrap(state.codingPlanRoom(for: parent))
        await room.task?.value
        let revision = room.revision
        let bridge = ChatBridge()
        state.setupChatBridge(bridge, for: window)
        state.rightInspectorWidth = 420
        let workspace = InspectorWorkspaceLayout(inspectorStarted: true) {
            CodingPlanWorkspace(room: room, returnToChat: nil)
        }
        .environment(state).environment(window).environment(bridge)
        .environment(WorkspaceDesignSession(window: window)).environment(RepositoryStatus())
        .frame(width: 1360, height: 760)
        let host = NSHostingController(rootView: workspace)
        let panel = NSWindow(contentViewController: host)
        panel.isReleasedWhenClosed = false
        panel.orderBack(nil)
        defer { panel.close() }

        let ask = try XCTUnwrap(bridge.askAboutSelectionHandler)
        ask(selection, .sideChat)
        func inspector() -> WindowState? {
            state.registeredWindows().first { $0.sideChatParentSessionID == parent }
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while inspector() == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        let chat = try XCTUnwrap(inspector())
        XCTAssertTrue(bridge.supportsSideChat)
        XCTAssertTrue(state.showRightSidebar)
        XCTAssertEqual(chat.attachments.first?.promptContext, Attachment.selection(selection).promptContext)
        XCTAssertTrue(window.attachments.isEmpty)
        let question = "What happens if the sixth backup fails?"
        let reply = "All five existing backups stay in place. The app only removes the oldest copy after it saves the new one."
        let id = UUID().uuidString
        await speaker.enqueueScript([.systemInit(sessionId: id), .assistantText(reply), .result(sessionId: id)], forCwd: repo.path)
        chat.inputText = question
        await state.send(in: chat)
        await state.streamState(in: chat).streamTask?.value
        let prompt = await speaker.receivedRequests.last?.prompt
        XCTAssertTrue(prompt?.contains(plan) == true)
        XCTAssertTrue(prompt?.contains(question) == true)
        XCTAssertEqual(state.streamState(in: chat).messages.filter { $0.role == .user }.map(\.content), [question])
        XCTAssertEqual(state.streamState(in: chat).messages.last?.content, reply)
        XCTAssertEqual(window.currentSessionId, parent)
        XCTAssertEqual(room.revision, revision)
        XCTAssertNil(room.plan.approvedVersionID)

        try await Task.sleep(for: .milliseconds(600))
        let tab = try XCTUnwrap(window.inspectorLayout.tabs.selectedTab?.kind.sideChat)
        XCTAssertEqual(tab.parentSessionID, parent)
        XCTAssertEqual(tab.sessionID, chat.currentSessionId)
        let view = host.view
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = "Plan and side chat"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
