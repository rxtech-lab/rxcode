import AppKit
import RxCodeChatKit
import RxCodeCore
import SwiftUI
import ViewInspector
import XCTest
@testable import RxCode

@MainActor
final class WorkspaceSidebarTests: XCTestCase {
    func testRemoteIndicatorFollowsTheLiveProviderAndFallsBackToSavedThreads() {
        let app = AppState(startBackgroundServices: false)
        let project = Project(name: "Atlas", path: "/atlas")
        let thread = ChatSession(id: "server", projectId: project.id, agentProvider: .remote).summary
        app.projects = [project]
        app.allSessionSummaries = [thread]
        XCTAssertTrue(app.usesRemoteRuntime(thread))

        app.updateState(thread.id) {
            $0.isStreaming = true
            $0.agentProvider = .codex
        }
        XCTAssertFalse(app.usesRemoteRuntime(thread))
        app.updateState(thread.id) { $0.agentProvider = .remote }
        XCTAssertTrue(app.usesRemoteRuntime(thread))
        XCTAssertEqual(app.sidebarRuns(in: WindowState()).first?.isRemote, true)
    }

    func testProjectAndThreadRowsFollowTheVisibleDestination() {
        let window = WindowState()
        let project = Project(name: "Atlas", path: "/atlas")
        window.selectedProject = project
        window.taskDetailProjectId = project.id
        window.currentSessionId = "thread"

        window.generalRoute = nil
        XCTAssertEqual(window.sidebarTreeSelection, .thread("thread"))
        window.generalRoute = .tasks
        XCTAssertEqual(window.sidebarTreeSelection, .project(project.id))
        window.taskDetailProjectId = nil
        XCTAssertNil(window.sidebarTreeSelection)
        for route in [GeneralRoute.scheduled, .briefing, .agents] {
            window.generalRoute = route
            XCTAssertNil(window.sidebarTreeSelection)
        }
        window.generalRoute = nil
        window.currentSessionId = nil
        XCTAssertEqual(window.sidebarTreeSelection, .project(project.id))
    }

    func testActivityAcrossProjectsCountsEachRunOnceAndPrioritizesApprovals() {
        let app = AppState(startBackgroundServices: false)
        let window = WindowState()
        let a = Project(name: "Atlas", path: "/atlas")
        let b = Project(name: "Beacon", path: "/beacon")
        app.projects = [a, b]
        app.sessionIdRedirect["pending-beacon"] = "beacon"
        app.taskBoards[b.id] = TaskBoard(tasks: [
            ProjectTask(projectId: b.id, title: "Fix indexing", status: .inProgress, sessionKey: "pending-beacon"),
            ProjectTask(projectId: b.id, title: "Waiting in queue", status: .inProgress, isQueued: true),
        ])
        app.allSessionSummaries = [
            ChatSession(id: "atlas", projectId: a.id, title: "Audit settings").summary,
            ChatSession(id: "beacon", projectId: b.id, title: "Agent thread").summary,
            ChatSession(id: "check", projectId: b.id, parentThreadId: "beacon", threadLabel: TaskCompletionCheckLabel.inProgress).summary,
            ChatSession(id: "old", projectId: a.id).summary,
        ]
        app.sessionActivity = [
            "atlas": SessionActivity(isStreaming: true, hasUncheckedCompletion: true),
            "beacon": SessionActivity(isStreaming: true),
            "old": SessionActivity(hasUncheckedCompletion: true),
        ]
        app.todoProgressBySession["beacon"] = .init(done: 1, total: 3, inProgress: true)
        window.pendingPermissions = [.init(id: "permission", toolName: "Edit", toolInput: [:], runToken: "run", sessionId: "pending-beacon")]
        let runs = app.sidebarRuns(in: window)
        XCTAssertEqual(runs.map(\.id), ["beacon", "atlas", "old"])
        XCTAssertEqual(runs.map(\.status), [.needsApproval, .running, .completedUnread])
        XCTAssertEqual(runs.first?.title, "Fix indexing")
        XCTAssertEqual(runs.first?.progress?.done, 1)
        window.pendingPermissions = []
        app.sessionActivity["beacon"] = .init(hasUncheckedCompletion: true)
        app.sessionActivity["check"] = .init(isStreaming: true)
        let updated = app.sidebarRuns(in: window)
        XCTAssertEqual(updated.map(\.id), ["atlas", "check", "old", "beacon"])
        XCTAssertEqual(updated.map(\.status), [.running, .verifying, .completedUnread, .completedUnread])
        XCTAssertEqual(updated.first { $0.id == "check" }?.title, "Fix indexing")
        app.sessionActivity.removeAll()
        XCTAssertTrue(app.sidebarRuns(in: window).isEmpty)
    }

    func testActiveNowShowsNewRunsAboveProjectHistoryAndUnreadCompletions() async throws {
        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let window = WindowState()
        let project = Project(name: "RxCode", path: "")
        let thread = ChatSession(id: "current", projectId: project.id, title: "Review sidebar changes")
        app.projects = [project]
        window.selectedProject = project
        window.currentSessionId = thread.id
        window.generalRoute = nil
        app.allSessionSummaries = [thread.summary]
        let sidebar = ProjectTreeView().frame(width: 290, height: 600)
            .background(ClaudeTheme.sidebarBackground)
            .environment(app).environment(window).environment(RepositoryStatus())
        let host = NSHostingView(rootView: sidebar)
        let panel = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 290, height: 600),
                             styleMask: [.borderless], backing: .buffered, defer: false)
        panel.contentView = host
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }

        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXRoleAttribute as CFString, &role)
        func hasPinnedRun() -> Bool {
            host.layoutSubtreeIfNeeded()
            // A button inside the project scroll area can disappear as history scrolls.
            return (host.accessibilityChildren() ?? []).contains {
                ($0 as AnyObject).accessibilityIdentifier?() == "sidebar-run-current"
            }
        }
        XCTAssertFalse(hasPinnedRun())
        app.todoProgressBySession[thread.id] = .init(done: 1, total: 3, inProgress: true)
        app.updateState(thread.id) { $0.isStreaming = true }
        let deadline = ContinuousClock.now + .seconds(2)
        while !hasPinnedRun() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(hasPinnedRun())
        host.displayIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = "macOS Active Sidebar"
        attachment.lifetime = .keepAlways
        add(attachment)

        for id in ["A", "B", "C"] {
            app.allSessionSummaries.append(ChatSession(id: id, projectId: project.id, title: id).summary)
            app.updateState(id) { $0.hasUncheckedCompletion = true }
        }
        XCTAssertEqual(app.sidebarRuns(in: window).first?.id, thread.id)
        app.updateState(thread.id) { $0.isStreaming = false }
        XCTAssertFalse(hasPinnedRun())
    }

    func testActiveNowExcludesAgentHubThreads() {
        let app = AppState(startBackgroundServices: false)
        let window = WindowState()
        let project = Project(name: "Atlas", path: "/atlas")
        let agent = AgentProfile(name: "Bello")
        app.projects = [project]
        app.agentProfiles = [agent]
        app.allSessionSummaries = [
            ChatSession(id: "project-thread", projectId: project.id).summary,
            ChatSession(id: "global-thread", projectId: Project.globalChatID).summary,
            ChatSession(id: "agent-conversation", projectId: agent.id).summary,
            ChatSession(id: "subagent-thread", projectId: agent.subagentProjectId).summary,
        ]
        app.sessionActivity = [
            "project-thread": SessionActivity(isStreaming: true),
            "global-thread": SessionActivity(hasUncheckedCompletion: true),
            "agent-conversation": SessionActivity(isStreaming: true),
        ]
        window.pendingPermissions = [
            .init(id: "permission", toolName: "Edit", toolInput: [:], runToken: "run", sessionId: "subagent-thread"),
        ]

        let runs = app.sidebarRuns(in: window)
        XCTAssertEqual(Set(runs.map(\.id)), ["project-thread", "global-thread"])

        app.sessionActivity["project-thread"] = nil
        app.sessionActivity["global-thread"] = nil
        XCTAssertTrue(app.sidebarRuns(in: window).isEmpty)
    }

    func testFinishedThreadsStayInActiveNowUntilViewed() {
        let app = AppState(startBackgroundServices: false)
        let window = WindowState()
        let a = Project(name: "Atlas", path: "/atlas")
        let b = Project(name: "Beacon", path: "/beacon")
        let visible = ChatSession(id: "visible", projectId: a.id)
        let covered = ChatSession(id: "covered", projectId: a.id)
        let background = ChatSession(id: "background", projectId: b.id)
        app.projects = [a, b]
        window.selectedProject = a
        app.allSessionSummaries = [visible.summary, covered.summary, background.summary]
        for thread in [visible, covered, background] {
            app.updateState(thread.id) { state in
                state.isStreaming = true
                state.messages = [ChatMessage(role: .assistant, content: "Finished")]
            }
        }
        let bridge = ChatBridge()
        func chat(focus: ControlActiveState) -> some View {
            Text("Chat")
                .modifier(ChatDetailModifiers())
                .environment(app).environment(window).environment(bridge)
                .environment(\.controlActiveState, focus)
        }
        app.sessionIdRedirect["pending-visible"] = visible.id
        window.currentSessionId = "pending-visible"
        let host = NSHostingView(rootView: chat(focus: .key))
        let hostWindow = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 360, height: 220),
                                  styleMask: [.titled], backing: .buffered, defer: false)
        hostWindow.contentView = host
        hostWindow.orderBack(nil)
        defer { hostWindow.orderOut(nil) }
        host.layoutSubtreeIfNeeded()
        app.finalizeStreamSession(for: visible.id, trackUnreadCompletion: true)
        host.rootView = chat(focus: .inactive)
        window.currentSessionId = covered.id
        host.layoutSubtreeIfNeeded()
        app.finalizeStreamSession(for: covered.id, trackUnreadCompletion: true)
        app.finalizeStreamSession(for: background.id, trackUnreadCompletion: true)
        let completed = app.sidebarRuns(in: window)
        XCTAssertEqual(completed.map(\.id), [covered.id, background.id])
        XCTAssertEqual(completed.map(\.status), [.completedUnread, .completedUnread])

        app.selectProject(b, in: window)
        XCTAssertEqual(app.sidebarRuns(in: window).map(\.id), [covered.id, background.id])
        window.isInitialized = true
        app.selectSession(id: background.id, in: window)
        XCTAssertEqual(app.sidebarRuns(in: window).map(\.id), [covered.id])
        window.currentSessionId = covered.id
        host.rootView = chat(focus: .key)
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(app.sidebarRuns(in: window).isEmpty)
    }

    func testSourceControlTargetsTheChatCheckoutAndTheProjectBoardRoot() {
        let app = AppState(startBackgroundServices: false)
        let window = WindowState()
        let project = Project(name: "Atlas", path: "/atlas")
        window.selectedProject = project
        window.generalRoute = nil
        window.pendingWorktreePath = "/pending"
        XCTAssertEqual(app.sourceControlPath(in: window), "/pending")
        window.currentSessionId = "thread"
        app.updateState("thread") { $0.worktreePath = "/preparing" }
        XCTAssertEqual(app.sourceControlPath(in: window), "/preparing")
        app.allSessionSummaries = [ChatSession(id: "thread", projectId: project.id, worktreePath: "/worktree").summary]
        XCTAssertEqual(app.sourceControlPath(in: window), "/worktree")
        window.generalRoute = .tasks
        XCTAssertEqual(app.sourceControlPath(in: window), "/atlas")
        window.selectedProject = app.globalChatProject
        XCTAssertNil(app.sourceControlPath(in: window))
    }

    func testWorkingTreeHandlesUnbornBranchMixedFilesRenamesAndDetachedWorktrees() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let empty = await RepositoryState.load(at: repo.path)
        XCTAssertEqual(empty, .notRepository)

        func git(_ args: [String]) async throws {
            if let error = await GitHelper.runWithError(args, at: repo.path) { XCTFail(error); throw CocoaError(.fileWriteUnknown) }
        }
        try await git(["init", "-b", "main"])
        let file = repo.appendingPathComponent("a[1].txt")
        try "original\n".write(to: file, atomically: false, encoding: .utf8)
        let stageError = await GitHelper.stage(paths: [file.lastPathComponent], at: repo.path)
        XCTAssertNil(stageError)
        let unstageError = await GitHelper.unstage(paths: [file.lastPathComponent], at: repo.path)
        XCTAssertNil(unstageError)
        try await git(["add", "-A"])
        try "updated\n".write(to: file, atomically: false, encoding: .utf8)
        guard case .ready(let initial) = await RepositoryState.load(at: repo.path) else { return XCTFail("Missing unborn branch") }
        XCTAssertEqual(initial.head, "main")
        XCTAssertEqual(initial.changes.staged.map(\.displayPath), [file.lastPathComponent])
        XCTAssertEqual(initial.changes.unstaged.map(\.displayPath), [file.lastPathComponent])
        try await git(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.test", "-c", "commit.gpgsign=false", "commit", "-m", "Fixture"])
        try await git(["mv", "a[1].txt", "new name"])
        guard case .ready(let renamed) = await RepositoryState.load(at: repo.path) else { return XCTFail("Missing rename") }
        XCTAssertEqual(renamed.changes.staged.first?.pathspecs, ["new name", "a[1].txt"])
        let worktree = root.appendingPathComponent("linked")
        try await git(["worktree", "add", "--detach", worktree.path, "HEAD"])
        guard case .ready(let detached) = await RepositoryState.load(at: worktree.path) else { return XCTFail("Missing worktree") }
        XCTAssertTrue(detached.isDetached)
        XCTAssertTrue(detached.changes.staged.isEmpty)
        XCTAssertTrue(detached.changes.unstaged.isEmpty)
        let actual = try FileManager.default.attributesOfItem(atPath: detached.root)
        let expected = try FileManager.default.attributesOfItem(atPath: worktree.path)
        XCTAssertEqual(actual[.systemFileNumber] as? NSNumber, expected[.systemFileNumber] as? NSNumber)
    }

    func testUnreadableCheckoutAndBrokenAncestorMetadataNeverOfferGitSetup() async throws {
        let fm = FileManager.default
        let repo = fm.temporaryDirectory.appending(path: UUID().uuidString)
        let child = repo.appending(path: "nested")
        try fm.createDirectory(at: child, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repo) }
        let initError = await GitHelper.initRepository(at: repo.path)
        XCTAssertNil(initError)
        if geteuid() != 0 {
            try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: repo.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: repo.path) }
            guard case .unavailable(let reason) = await RepositoryState.load(at: repo.path) else {
                return XCTFail("A readable directory without search permission offered Git setup")
            }
            XCTAssertFalse(reason.isEmpty)
        }
        try fm.removeItem(at: repo.appending(path: ".git/HEAD"))
        guard case .unavailable(let reason) = await RepositoryState.load(at: child.path) else {
            return XCTFail("Broken Git metadata in the parent was treated as a new repository")
        }
        XCTAssertTrue(reason.contains(".git"))
        XCTAssertFalse(fm.fileExists(atPath: child.appending(path: ".git").path))
    }

    func testRepositoryRecoversAutomaticallyWhenTheFolderReturns() async throws {
        let fm = FileManager.default
        let repo = fm.temporaryDirectory.appending(path: UUID().uuidString)
        let status = RepositoryStatus()
        let observer = Task { await status.observe(repo.path) }
        defer { observer.cancel(); try? fm.removeItem(at: repo) }
        try await waitForRepository(status) { if case .unavailable = $0 { true } else { false } }
        let selectionError = await status.reopen(repo.deletingLastPathComponent(), for: repo.path)
        XCTAssertTrue(selectionError?.contains(repo.path) == true)
        XCTAssertEqual(status.path, repo.path)
        try fm.createDirectory(at: repo, withIntermediateDirectories: false)
        let initError = await GitHelper.runWithError(["init", "-b", "restored"], at: repo.path)
        XCTAssertNil(initError)
        try await waitForRepository(status) { if case .ready(let tree) = $0 { tree.head == "restored" } else { false } }
        let branchError = await GitHelper.runWithError(["symbolic-ref", "HEAD", "refs/heads/next"], at: repo.path)
        XCTAssertNil(branchError)
        try await waitForRepository(status) { if case .ready(let tree) = $0 { tree.head == "next" } else { false } }
        let reopenError = await status.reopen(repo, for: repo.path)
        XCTAssertNil(reopenError)
        observer.cancel()
        await observer.value
    }

    func testInitializeRechecksTheFolderBeforeCreatingMetadata() async throws {
        let fm = FileManager.default
        let repo = fm.temporaryDirectory.appending(path: UUID().uuidString)
        let child = repo.appending(path: "checkout")
        try fm.createDirectory(at: child, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repo) }
        let status = RepositoryStatus()
        let observer = Task { await status.observe(child.path) }
        defer { observer.cancel() }
        try await waitForRepository(status) { $0 == .notRepository }
        let initError = await GitHelper.initRepository(at: repo.path)
        XCTAssertNil(initError)
        let error = await status.initialize(at: child.path)
        XCTAssertNil(error)
        XCTAssertFalse(fm.fileExists(atPath: child.appending(path: ".git").path))
        guard case .ready = status.state else { return XCTFail("Expected the existing parent checkout") }
    }

    private func waitForRepository(_ status: RepositoryStatus, matching condition: (RepositoryState) -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        while !condition(status.state) {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for repository state. Current state is \(status.state)")
                throw CocoaError(.fileReadUnknown)
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}
