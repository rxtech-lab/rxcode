import Foundation
import RxCodeCore
import XCTest
@testable import RxCode

@MainActor
final class ProjectFolderTests: XCTestCase {
    func testMoveBlocksNewAndExistingChatUntilRelinked() async throws {
        let persistence = MockAppStatePersistence()
        let state = AppState(persistence: persistence, startBackgroundServices: false)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let old = root.appending(path: "Original")
        let moved = root.appending(path: "Moved")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let project = Project(name: "My project", path: old.path, cloudId: "linked")
        state.projects = [project]
        let backend = MockAgentBackend(provider: .codex)
        state.agentBackendOverrides[.codex] = backend
        state.memoryEnabled = false
        let draft = WindowState()
        let thread = WindowState()
        let id = UUID().uuidString
        thread.currentSessionId = id
        state.updateState(id) {
            $0.agentProvider = .codex
            $0.providerSessionIds = [AgentProvider.codex.rawValue: id]
            $0.messages = [ChatMessage(role: .assistant, content: "Earlier reply")]
        }
        for window in [draft, thread] {
            window.selectedProject = project
            window.sessionAgentProvider = .codex
            window.inputText = "Continue"
            state.registerLiveWindow(window)
        }
        draft.attachments = [Attachment(type: .image, name: "clipboard.png")]
        try FileManager.default.moveItem(at: old, to: moved)
        for window in [draft, thread] {
            await state.send(in: window)
            XCTAssertEqual(window.unavailableProjectPath, old.path)
            XCTAssertEqual(window.inputText, "Continue")
        }
        XCTAssertEqual(draft.attachments.first?.name, "clipboard.png")
        XCTAssertNil(draft.currentSessionId)
        XCTAssertEqual(thread.currentSessionId, id)
        let blocked = await backend.receivedRequests
        XCTAssertTrue(blocked.isEmpty)

        try await state.changeProjectFolder(project, to: moved, in: thread)
        var expected = project
        expected.path = moved.path
        let saved = await persistence.loadProjects()
        XCTAssertEqual(saved, [expected])
        XCTAssertEqual(draft.selectedProject, expected)
        XCTAssertEqual(thread.selectedProject, expected)
        XCTAssertNil(draft.unavailableProjectPath)
        XCTAssertNil(thread.unavailableProjectPath)
        XCTAssertEqual(state.sessionStates[id]?.messages.first?.content, "Earlier reply")
        XCTAssertEqual(thread.currentSessionId, id)
        XCTAssertEqual(thread.inputText, "Continue")

        await backend.enqueueScript([.systemInit(sessionId: id), .result(sessionId: id)], forCwd: moved.path)
        await state.send(in: thread)
        await state.sessionStates[id]?.streamTask?.value
        let requests = await backend.receivedRequests
        XCTAssertEqual(requests.first?.cwd, moved.path)
        XCTAssertEqual(requests.first?.sessionId, id)
    }

    func testManualChangeRejectsAnotherProjectsFolderAndNonDirectories() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let window = WindowState()
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let folder = root.appending(path: "Other")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "readme")
        try Data().write(to: file)
        let alias = root.appending(path: "alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder)
        let project = Project(name: "Custom", path: root.path, gitHubRepo: "org/old")
        let other = Project(name: "Other", path: folder.path)
        state.projects = [project, other]
        window.selectedProject = project
        for invalid in [file, folder, alias, root.appending(path: "Absent")] {
            do {
                try await state.changeProjectFolder(project, to: invalid, in: window)
                XCTFail("Accepted \(invalid.path)")
            } catch {
                XCTAssertEqual(state.projects, [project, other])
                XCTAssertEqual(window.selectedProject, project)
            }
        }
        let replacement = root.appending(path: "Replacement")
        try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: true)
        try await state.changeProjectFolder(project, to: replacement, in: window)
        XCTAssertEqual(window.selectedProject?.path, replacement.path)
        XCTAssertEqual(window.selectedProject?.name, "Custom")
        XCTAssertNil(window.selectedProject?.gitHubRepo)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path))
    }

    func testWatchDetectsMoveWhileChatRemainsOpen() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let source = root.appending(path: "Original")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let window = WindowState()
        let project = Project(name: "Project", path: source.path)
        state.projects = [project]
        window.selectedProject = project
        window.unavailableProjectPath = source.path
        let watch = Task { await state.observeProjectFolder(in: window) }
        defer { watch.cancel() }
        let deadline = ContinuousClock.now + .seconds(6)
        while window.unavailableProjectPath != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNil(window.unavailableProjectPath)
        try FileManager.default.moveItem(at: source, to: root.appending(path: "Renamed"))
        while window.unavailableProjectPath == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(window.unavailableProjectPath, source.path)
    }
}
