import XCTest
import RxCodeCore
@testable import RxCode

@MainActor
final class ProjectChatLinkTests: XCTestCase {
    private let base = "rxcode://chat?git=https%3A%2F%2Fgithub.com%2Fsirily11%2Fhkust-new-alumni-app.git&prompt="

    func testDraftOpensOnlyInRequestedProjectWithoutSending() async throws {
        let link = try XCTUnwrap(ProjectChatLink(URL(string: base + "C%2B%2B%20%26%20%23%0A%E6%84%8F%E8%A6%8B")!))
        XCTAssertEqual(link.repository, "sirily11/hkust-new-alumni-app")
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let project = Project(name: "Different local name", path: "/example")
        state.projects = [project]
        let window = WindowState()
        window.selectedProject = project
        window.generalRoute = .tasks
        state.presentChatDraft(link.prompt, projectID: project.id, in: window)
        XCTAssertEqual(window.inputText, "C++ & #\n意見")
        XCTAssertNil(window.generalRoute)
        XCTAssertTrue(window.requestInputFocus)
        XCTAssertNil(window.currentSessionId)
        XCTAssertTrue(window.messageQueue.isEmpty)
        XCTAssertTrue(state.sessionStates.isEmpty)
        window.sessionModel = "selected-model"
        window.pendingWorktreePath = "/worktree"
        state.presentChatDraft("another", projectID: project.id, in: window)
        XCTAssertEqual(window.inputText, link.prompt)
        XCTAssertEqual(window.sessionModel, "selected-model")
        XCTAssertEqual(window.pendingWorktreePath, "/worktree")
        XCTAssertTrue(window.showError)
        let other = WindowState()
        other.selectedProject = project
        state.presentChatDraft(link.prompt, projectID: UUID(), in: other)
        XCTAssertTrue(other.inputText.isEmpty)
    }

    func testExistingWindowSwitchesProjectsAndPreservesOutgoingThreadDraft() {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let previous = Project(name: "Previous", path: "/previous")
        let target = Project(name: "Target", path: "/target")
        state.projects = [previous, target]
        let window = WindowState()
        window.isInitialized = true
        window.selectedProject = previous
        window.currentSessionId = "old-thread"
        window.inputText = "Keep my notes"
        state.desktopChatDraft = ProjectChatDraft(projectID: target.id, prompt: "Review this")

        state.consumeProjectChatDraft(in: window)

        XCTAssertEqual(window.selectedProject?.id, target.id)
        XCTAssertNil(window.currentSessionId)
        XCTAssertNil(window.generalRoute)
        XCTAssertEqual(window.draftTexts["old-thread"], "Keep my notes")
        XCTAssertEqual(window.inputText, "Review this")
        XCTAssertTrue(window.requestInputFocus)
        XCTAssertNil(state.desktopChatDraft)
        XCTAssertFalse(window.isProjectWindow)
    }

    func testDraftWaitsForStartupAndIsConsumedOnlyOnce() async {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let project = Project(name: "Target", path: "/target")
        state.projects = [project]
        let window = WindowState()
        let draft = ProjectChatDraft(projectID: project.id, prompt: "Review this")
        state.desktopChatDraft = draft
        state.consumeProjectChatDraft(in: window)
        XCTAssertEqual(state.desktopChatDraft, draft)
        XCTAssertTrue(window.inputText.isEmpty)

        await state.initializeWindow(window)
        state.consumeProjectChatDraft(in: window)
        XCTAssertNil(window.generalRoute)
        XCTAssertEqual(window.inputText, draft.prompt)
        XCTAssertNil(state.desktopChatDraft)

        window.inputText = "Edited"
        state.consumeProjectChatDraft(in: window)
        XCTAssertEqual(window.inputText, "Edited")
        XCTAssertFalse(window.showError)
    }

    func testLinkLeavesCurrentThreadInSameProjectWithoutOverwritingNewChatDraft() {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let project = Project(name: "Target", path: "/target")
        state.projects = [project]
        let window = WindowState()
        window.isInitialized = true
        window.selectedProject = project
        window.currentSessionId = "existing"
        window.inputText = "Thread draft"
        window.draftTexts[state.newDraftKey(for: window)] = "New chat draft"

        state.presentChatDraft("Incoming", projectID: project.id, in: window)

        XCTAssertNil(window.currentSessionId)
        XCTAssertNil(window.generalRoute)
        XCTAssertEqual(window.draftTexts["existing"], "Thread draft")
        XCTAssertEqual(window.inputText, "New chat draft")
        XCTAssertTrue(window.showError)
    }

    func testInvalidLinksCannotOpenChat() {
        for value in [base, base + "%20%0A", base + "text&send=true", base + "one&prompt=two",
                      base + "a%00b", base + String(repeating: "x", count: 32769),
                      "rxcode://chat?git=file:///local&prompt=text",
                      "rxcode://chat?git=https://github.com.example/a/b&prompt=text",
                      "rxcode://thread?git=https://github.com/a/b&prompt=text"] {
            XCTAssertNil(ProjectChatLink(URL(string: value)!))
        }
    }

    func testGitOriginBeatsStaleMetadataAndFolderName() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let link = try XCTUnwrap(ProjectChatLink(URL(string: base + "Review")!))
        let project = Project(name: "hkust-new-alumni-app", path: folder.path, gitHubRepo: link.repository)
        _ = try await GitHelper.readOutput(["init"], at: folder.path)
        _ = try await GitHelper.readOutput(["remote", "add", "origin", "https://github.com/other/hkust-new-alumni-app.git"], at: folder.path)
        let wrong = await link.match(in: [project])
        XCTAssertNil(wrong)
        _ = try await GitHelper.readOutput(["remote", "set-url", "origin", "git@github.com:Sirily11/HKUST-new-alumni-app.git"], at: folder.path)
        let local = Project(name: "alumni", path: folder.path)
        let match = await link.match(in: [local])
        XCTAssertEqual(match?.id, local.id)
    }
}
