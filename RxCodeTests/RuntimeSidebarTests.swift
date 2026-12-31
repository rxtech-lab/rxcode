import AppKit
import RuntimeProtocol
@testable import RxCodeChatKit
import RxCodeCore
import SwiftUI
import XCTest
@testable import RxCode

extension RemoteRuntimeChatTests {
    @MainActor private final class SidebarHost {
        let machine: ExecutionMachine
        let directory: RuntimeDirectory
        var status: RuntimeStatus
        var workspaces: [RuntimeWorkspace] = []
        var runs: [RuntimeRun] = []
        var fetched: [UUID] = []
        var decisions: [(run: UUID, approval: UUID, allow: Bool)] = []
        lazy var session = PairedRuntimeSession(
            machine: .init(id: machine.id, name: machine.name, isConnected: true), directory: directory
        ) { [weak self] command in
            guard let self else { throw CancellationError() }
            var reply = RuntimeReply()
            switch command {
            case .status:
                directory.updateStatus(status, on: machine, route: "Direct")
                reply.status = status
            case .workspaces: reply.workspaces = workspaces
            case .runs:
                reply.runs = runs.map { run in
                    var summary = run
                    summary.events = []
                    return summary
                }
            case .fetch(let id, let after):
                fetched.append(id)
                guard var turn = runs.first(where: { $0.id == id }) else { throw RuntimeFailure("Unknown run") }
                turn.events = Array(turn.events.dropFirst(after))
                reply.runs = [turn]
            case .decide(let id, let approval, let allow):
                decisions.append((id, approval, allow))
            default:
                XCTFail("Opening the runtime sidebar must not start or interrupt a turn.")
                throw RuntimeFailure("Unexpected command")
            }
            return reply
        }

        init(id: String, defaults: UserDefaults, name: String = "Build Server") throws {
            machine = ExecutionMachine(id: id, direct: nil, relay: nil, name: name)
            directory = RuntimeDirectory(defaults: defaults)
            status = RuntimeStatus(name: machine.name, system: "Linux", architecture: "arm64",
                                   version: "test", cores: 8, memory: 0, uptime: 0, availableDisk: nil, active: 0,
                                   pending: 0, installed: [.codex, .claude], permissions: RuntimePermission.invited,
                                   lingers: nil, capabilities: [.projects, .conversations, .approvals])
            try directory.recordContact(with: machine, hostName: machine.name)
        }
    }

    func testRuntimeSidebarRequiresUnambiguousProjectIdentity() throws {
        let local = Project(name: "Atlas", path: "/local/Atlas", gitHubRepo: "Team/Atlas", cloudId: "board")
        let other = Project(name: "Atlas", path: "/other/Atlas", gitHubRepo: "team/atlas", cloudId: "other")
        let repository = try XCTUnwrap(RuntimeWorkspace.repositoryID(for: "git@github.com:team/atlas.git"))
        let remote = UUID()
        func workspace(_ git: String?, _ cloud: String?, id: UUID? = nil) -> RuntimeWorkspace {
            .init(id: id ?? remote, path: "/workspaces/Atlas", branch: nil, revision: nil, dirty: false,
                  repositoryID: git, flowcyProjectID: cloud)
        }
        let index = RuntimeProjectIndex([local])
        XCTAssertEqual(index.projectID(for: workspace(repository, nil)), local.id)
        XCTAssertEqual(index.projectID(for: workspace(nil, "board")), local.id)
        XCTAssertEqual(index.projectID(for: workspace(nil, nil)), remote)
        XCTAssertEqual(index.projectID(for: workspace(repository, "other")), remote)
        XCTAssertEqual(index.projectID(for: workspace("different", "board")), remote)
        XCTAssertEqual(index.projectID(for: workspace(nil, nil, id: local.id)), local.id)
        let multiple = RuntimeProjectIndex([other, local])
        XCTAssertEqual(multiple.projectID(for: workspace(repository, nil)), remote)
        XCTAssertEqual(multiple.projectID(for: workspace(repository, "board")), local.id)
        XCTAssertEqual(multiple.projectID(for: workspace(repository, "board", id: other.id)), other.id)
    }

    func testRuntimeSidebarMatchesLocalGitOriginWithoutGitHubMetadata() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = Project(name: "Local", path: root.path)
        _ = try await GitHelper.readOutput(["init", "-q"], at: root.path)
        _ = try await GitHelper.readOutput(["remote", "add", "origin", "git@code.example:org/team/app.git"], at: root.path)
        let origins = await RuntimeProjectIndex.origins(at: [root.path])
        let workspace = RuntimeWorkspace(id: UUID(), path: "/linux/app", branch: nil, revision: nil, dirty: false,
            repositoryID: RuntimeWorkspace.repositoryID(for: "https://code.example/org/team/app"))
        XCTAssertEqual(RuntimeProjectIndex([project], origins: origins).projectID(for: workspace), project.id)
    }

    func testRuntimeSidebarMergesRemoteCheckoutAndOpensOriginalWorkspace() async throws {
        let suite = "runtime.sidebar.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = try SidebarHost(id: "linux", defaults: defaults, name: "kvm4")
        let project = Project(name: "github-pm", path: "", gitHubRepo: "RxTech-Lab/github-pm", cloudId: "board")
        let workspace = RuntimeWorkspace(id: UUID(), path: "/root/.local/share/rxcode/workspaces/github-pm",
            branch: "main", revision: nil, dirty: false,
            repositoryID: RuntimeWorkspace.repositoryID(for: "https://github.com/rxtech-lab/github-pm.git"),
            flowcyProjectID: "board")
        host.workspaces = [workspace]
        var previous = RuntimeRun(submission: .init(workspace: workspace.id, provider: .codex, prompt: "Review changes"))
        previous.phase = .completed
        var phone = RuntimeRun(submission: .init(workspace: workspace.id, provider: .claude, prompt: "Run the Linux tests"))
        phone.phase = .running
        host.runs = [previous, phone]
        await host.session.refresh()

        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        app.projects = [project, Project(name: "agent-skills", path: ""), Project(name: "flowcy-lint", path: "")]
        let local = ChatSession(id: "local", projectId: project.id, title: "Update the release notes").summary
        let mirror = ChatSession(id: "mirror", projectId: project.id, title: "Review the latest changes",
                                 agentProvider: .remote, model: "linux::codex::").summary
        app.allSessionSummaries = [local, mirror]
        app.remoteConversationIDs = [mirror.id: previous.id]
        app.core.runtimeHistory.reconcile([host.session.machine]) { _ in host.session }
        let remote = app.core.runtimeHistory.projects(matching: app.projects)
        XCTAssertEqual(remote.map(\.projectID), [project.id])
        let history = DesktopProjectHistory(project: project.id, local: app.allSessionSummaries,
            nativeIDs: app.remoteConversationIDs, threads: remote.flatMap(\.threads))
        XCTAssertEqual(history.summaries.count, 3)
        XCTAssertTrue(history.summaries.allSatisfy { $0.projectId == project.id })
        XCTAssertEqual(history.remoteOnly.count, 1)
        XCTAssertEqual(history.remote[mirror.id]?.destination.workspace, workspace.id)
        let thread = try XCTUnwrap(history.remoteOnly.first.flatMap { history.remote[$0] })
        XCTAssertEqual(thread.destination.workspace, workspace.id)
        XCTAssertEqual(thread.destination.conversation, phone.id)
        let state = WindowState()
        state.selectedProject = project
        let activity = app.sidebarRuns(in: state)
        XCTAssertEqual(activity.map(\.projectName), [project.name])
        XCTAssertEqual(activity.first?.projectID, project.id)
        XCTAssertEqual(activity.first?.runtime?.id, thread.destination.id)
        let sidebar = ProjectTreeView().frame(width: 340, height: 590)
            .background(ClaudeTheme.sidebarBackground).environment(app).environment(state).environment(RepositoryStatus())
        try await captureRuntimeView(sidebar, name: "macOS Merged Runtime Sidebar")
        let chat = RuntimeSidebarChat(destination: thread.destination)
            .frame(width: 760, height: 580).background(ClaudeTheme.background).environment(app).environment(state)
        try await captureRuntimeView(chat, name: "macOS Merged Runtime Chat")
        XCTAssertTrue(host.fetched.contains(phone.id))
        XCTAssertEqual(app.allSessionSummaries.map(\.id), [local.id, mirror.id])

        state.isInitialized = true
        state.currentSessionId = local.id
        state.inputText = "Unsent local draft"
        app.updateState(local.id) { $0.isStreaming = true }
        app.selectSession(id: mirror.id, in: state)
        XCTAssertNotNil(state.conversationOpening)
        app.openConversation(try XCTUnwrap(activity.first).conversationRequest, in: state)
        XCTAssertNil(state.conversationOpening)
        XCTAssertEqual(state.selectedProject?.id, project.id)
        XCTAssertEqual(state.runtimeThread?.workspaceID, workspace.id)
        XCTAssertEqual(state.runtimeThread?.conversationID, phone.id)
        XCTAssertEqual(state.draftTexts[local.id], "Unsent local draft")
        XCTAssertNil(state.generalRoute)
        XCTAssertNil(state.currentSessionId)

        let localRun = try XCTUnwrap(app.sidebarRuns(in: state).first { $0.id == local.id })
        app.openConversation(localRun.conversationRequest, in: state)
        XCTAssertNil(state.runtimeThread)
        XCTAssertEqual(state.currentSessionId, local.id)
        XCTAssertEqual(state.inputText, "Unsent local draft")
    }

    func testRuntimeSidebarPreservesMacMappingsWithoutCombiningPhoneOrTaskRoots() async throws {
        let suite = "runtime.sidebar.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = try SidebarHost(id: "alpha", defaults: defaults)
        let workspace = RuntimeWorkspace(id: UUID(), path: "Atlas", branch: nil, revision: nil, dirty: false)
        let project = workspace.id
        let legacyID = UUID()
        let mac = RuntimeRun(submission: .init(workspace: project, provider: .codex, prompt: "Check build", taskID: legacyID))
        let phone = RuntimeRun(submission: .init(workspace: project, provider: .codex, prompt: "Check build"))
        let task = RuntimeRun(submission: .init(workspace: project, provider: .codex, prompt: "Check build", taskID: UUID()))
        let macReply = RuntimeRun(submission: .init(workspace: project, parent: mac.id, provider: .codex, prompt: "Continue"))
        let phoneReply = RuntimeRun(submission: .init(workspace: project, parent: phone.id, provider: .codex, prompt: "Continue"))
        let local = ChatSession(id: "local", projectId: project, title: "Mac title", agentProvider: .remote,
                                model: "alpha::codex::").summary
        host.workspaces = [workspace]
        host.runs = [mac, task, phone, macReply, phoneReply,
                     RuntimeRun(submission: .init(agent: UUID(), provider: .codex, prompt: "Private chat")),
                     RuntimeRun(submission: .init(workspace: project, agent: UUID(), provider: .codex,
                                                  prompt: "Assignment", delegatedBy: UUID()))]
        await host.session.refresh()
        let source = try XCTUnwrap(DesktopRuntimeProject.projects(on: host.session).first)
        XCTAssertEqual(source.threads.count, 3)

        let history = DesktopProjectHistory(project: project, local: [local], nativeIDs: [local.id: legacyID],
                                            threads: source.threads)
        XCTAssertEqual(history.summaries.count, 3)
        XCTAssertEqual(history.remote[local.id]?.conversation.latest.id, macReply.id)
        XCTAssertEqual(history.remoteOnly.count, 2)
        XCTAssertEqual(Set(history.remoteOnly.compactMap { history.remote[$0]?.conversation.latest.id }), [phoneReply.id, task.id])

        let other = try SidebarHost(id: "beta", defaults: defaults)
        other.workspaces = [workspace]
        other.runs = host.runs
        await other.session.refresh()
        let second = try XCTUnwrap(DesktopRuntimeProject.projects(on: other.session).first)
        let both = DesktopProjectHistory(project: project, local: [local], nativeIDs: [local.id: mac.id],
                                         threads: second.threads + source.threads)
        XCTAssertEqual(Set(both.summaries.map(\.id)).count, 6)
        XCTAssertEqual(both.remote[local.id]?.session.machine.id, "alpha")

        host.runs.append(RuntimeRun(submission: .init(workspace: project, provider: .codex,
                                                      prompt: "Another board card", taskID: legacyID)))
        await host.session.refresh()
        let ambiguous = DesktopProjectHistory(project: project, local: [local], nativeIDs: [local.id: legacyID],
                                              threads: DesktopRuntimeProject.projects(on: host.session).flatMap(\.threads))
        XCTAssertNil(ambiguous.remote[local.id])
        XCTAssertEqual(ambiguous.remoteOnly.count, 4)

        host.status.capabilities = ["projects"]
        host.directory.updateStatus(host.status, on: host.machine, route: "Direct")
        XCTAssertTrue(DesktopRuntimeProject.projects(on: host.session).isEmpty)
    }

    func testRuntimeSidebarShowsPhoneStartedWorkWithoutALocalClone() async throws {
        let suite = "runtime.sidebar.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = try SidebarHost(id: "fixture", defaults: defaults)
        let linked = RuntimeWorkspace(id: UUID(), path: "Atlas", branch: "main", revision: nil, dirty: false)
        let remote = RuntimeWorkspace(id: UUID(), path: "Beacon", branch: "main", revision: nil, dirty: false)
        let project = Project(id: linked.id, name: linked.path, path: "")
        host.workspaces = [linked, remote]
        var phone = RuntimeRun(submission: .init(workspace: remote.id, provider: .codex,
                                                prompt: "Check the release build"))
        phone.session = "fixture"
        phone.phase = .completed
        phone.events = [.init(id: 1, kind: .text, text: "The **release build** passed on Linux.")]
        var followUp = RuntimeRun(submission: .init(workspace: remote.id, parent: phone.id, provider: .codex,
                                                   prompt: "Run the smoke tests"))
        followUp.phase = .waiting
        followUp.pending = RuntimeApproval(detail: "Run the smoke tests?", expires: Date().addingTimeInterval(60))
        followUp.events = [.init(id: 1, kind: .text, text: "The suite is ready to run.")]
        host.runs = [phone, followUp,
                     RuntimeRun(submission: .init(workspace: linked.id, provider: .claude,
                                                  prompt: "Review the patch"))]
        await host.session.refresh()
        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        app.projects = [project]
        app.allSessionSummaries = [ChatSession(id: "local", projectId: linked.id, title: "Update documentation").summary]
        app.core.runtimeHistory.reconcile([host.session.machine]) { _ in host.session }
        let folder = try XCTUnwrap(app.core.runtimeHistory.projects(matching: app.projects).first { $0.workspace.id == remote.id })
        XCTAssertEqual(folder.threads.count, 1)
        XCTAssertEqual(folder.threads.first?.conversation.id, phone.id)
        XCTAssertEqual(folder.threads.first?.status, .awaitingPermission)
        let state = WindowState()
        state.selectedProject = project
        let activity = app.sidebarRuns(in: state)
        XCTAssertEqual(activity.map(\.status), [.needsApproval, .running])
        XCTAssertEqual(activity.map(\.title), ["Check the release build", "Review the patch"])
        XCTAssertTrue(activity.allSatisfy(\.isRemote))
        XCTAssertEqual(activity.first?.runtime?.workspace, remote.id)
        XCTAssertEqual(activity.first?.runtime?.conversation, phone.id)
        XCTAssertEqual(activity.last?.runtime?.workspace, linked.id)
        let sidebar = ProjectTreeView().frame(width: 294, height: 580)
            .background(ClaudeTheme.sidebarBackground).environment(app).environment(state).environment(RepositoryStatus())
        let chat = RuntimeSidebarChat(destination: .init(session: host.session, workspace: remote.id,
                                                          conversation: phone.id))
            .frame(width: 760, height: 580).background(ClaudeTheme.background)
            .environment(app).environment(state)
        try await captureRuntimeView(sidebar, name: "macOS Runtime Sidebar")
        try await captureRuntimeView(chat, name: "macOS Runtime Handoff")
        XCTAssertTrue(host.fetched.contains(followUp.id))
        XCTAssertTrue(host.fetched.contains(phone.id))
        XCTAssertEqual(app.projects.map(\.id), [linked.id])
        XCTAssertEqual(app.allSessionSummaries.map(\.id), ["local"])
    }

    func testActiveNowOpensRemoteRunsInMainWindowFromPreviewAndShowAll() async throws {
        let suite = "runtime.sidebar.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = try SidebarHost(id: "linux", defaults: defaults)
        let workspace = RuntimeWorkspace(id: UUID(), path: "Atlas", branch: "main", revision: nil, dirty: false)
        host.workspaces = [workspace]
        let prompts = ["Check the release build", "Review the patch", "Run the smoke tests", "Update the documentation"]
        host.runs = prompts.map { prompt in
            RuntimeRun(submission: .init(workspace: workspace.id, provider: .codex, prompt: prompt))
        }
        host.runs[0].phase = .waiting
        host.runs[0].pending = .init(detail: "Run the release build on Linux?", expires: .now.addingTimeInterval(600))
        host.runs[0].events = [.init(id: 1, kind: .text, text: "The tests passed. The release build is ready to run.")]
        await host.session.refresh()
        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        app.onboardingCompleted = true
        app.core.runtimeHistory.reconcile([host.session.machine]) { _ in host.session }
        let state = WindowState()
        state.isInitialized = true
        state.generalRoute = nil
        let runs = app.sidebarRuns(in: state)
        XCTAssertEqual(runs.map(\.title), prompts)
        let first = try XCTUnwrap(runs.first)
        let last = try XCTUnwrap(runs.last)
        let root = MainView().environment(app).environment(state).environment(ChatBridge())
            .environment(WorkspaceBrowser()).environment(WorkspaceDesignSession())
            .frame(width: 1160, height: 740)
        let controller = NSHostingController(rootView: root)
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { window.close() }
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXRoleAttribute as CFString, &role)

        func press(_ identifier: String, in panel: NSWindow) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            repeat {
                var nodes: [AnyObject] = [panel]
                while let node = nodes.popLast() {
                    if node.accessibilityIdentifier?() == identifier {
                        XCTAssertEqual(node.accessibilityPerformPress?(), true)
                        return
                    }
                    nodes.append(contentsOf: (node.accessibilityChildren?() ?? []).map { $0 as AnyObject })
                }
                try await Task.sleep(for: .milliseconds(30))
            } while ContinuousClock.now < deadline
            throw RuntimeFailure("Missing button: \(identifier)")
        }

        func verifyDetail(_ run: SidebarRun) async throws {
            let id = try XCTUnwrap(run.runtime?.conversation)
            let deadline = ContinuousClock.now + .seconds(5)
            while (!host.fetched.contains(id) || window.attachedSheet != nil), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(30))
            }
            XCTAssertTrue(host.fetched.contains(id))
            XCTAssertNil(window.attachedSheet)
            XCTAssertEqual(state.runtimeThread?.conversationID, id)
            XCTAssertEqual(state.sidebarTreeSelection, .thread(run.id))
            XCTAssertNil(state.currentSessionId)
            XCTAssertNil(state.selectedProject)
        }

        try await press("sidebar-run-\(first.id)", in: window)
        try await verifyDetail(first)
        // The test host can start at AppKit's minimum sidebar width.
        func splitView(in view: NSView) -> NSSplitView? {
            if let split = view as? NSSplitView, split.isVertical { return split }
            return view.subviews.lazy.compactMap { splitView(in: $0) }.first
        }
        splitView(in: controller.view)?.setPosition(290, ofDividerAt: 0)
        try await Task.sleep(for: .milliseconds(350))
        try captureRuntimeScreenshot(controller.view.superview ?? controller.view, name: "Active now remote thread in main window")
        try await press("sidebar-show-all-runs", in: window)
        let deadline = ContinuousClock.now + .seconds(3)
        while window.attachedSheet == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        try await press("sidebar-run-\(last.id)", in: XCTUnwrap(window.attachedSheet))
        try await verifyDetail(last)
        state.generalRoute = .tasks
        XCTAssertNil(state.runtimeThread)
        XCTAssertTrue(app.allSessionSummaries.isEmpty)
    }

    func testRuntimeSidebarSheetKeepsLongApprovalActionsVisible() async throws {
        let theme = ThemeStore.shared.current
        ThemeStore.shared.current = .claude
        defer { ThemeStore.shared.current = theme }
        let suite = "runtime.sidebar.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = try SidebarHost(id: "linux", defaults: defaults, name: "kvm4")
        let workspace = RuntimeWorkspace(id: UUID(), path: "/root/.local/share/rxcode/workspaces/rxlab-auth",
                                         branch: "main", revision: nil, dirty: false)
        host.workspaces = [workspace]
        var run = RuntimeRun(submission: .init(workspace: workspace.id, provider: .codex,
            prompt: "Check the admin user sheet and run the browser tests."))
        run.phase = .waiting
        let approval = RuntimeApproval(detail: """
            Bash /bin/sh -lc "find node_modules/next/dist/docs/app -iname '*server-and-client*' -exec head -95 {} \\\\; ; \
            cat actions/admin/users/update.ts actions/admin/users/roles.ts; cat components/admin/user-sheet.tsx | head -180; \
            grep -in role components/admin/user-list.tsx; ls node_modules/@mui/material-nextjs; cat next.config.ts; \
            bunx playwright install chromium"
            """, expires: .now.addingTimeInterval(600))
        run.pending = approval
        run.events = [
            .init(id: 1, kind: .text, text: "I found the **user sheet** and its role settings. I’ll check the form and test setup."),
            .init(id: 2, kind: .tool, text: "Bash", tool: .init(id: "list", name: "Bash",
                inputJSON: #"{"command":"ls components/admin"}"#, output: "user-sheet.tsx", failed: false)),
            .init(id: 3, kind: .decision, text: "Allowed once"),
            .init(id: 4, kind: .tool, text: "Bash", tool: .init(id: "read", name: "Bash",
                inputJSON: #"{"command":"cat package.json"}"#, output: "{}", failed: false)),
            .init(id: 5, kind: .decision, text: "Allowed once"),
            .init(id: 6, kind: .tool, text: "Bash", tool: .init(id: "check", name: "Bash",
                inputJSON: #"{"command":"find node_modules/next/dist/docs/app"}"#)),
        ]
        host.runs = [run]
        let destination = RuntimeSidebarDestination(session: host.session, workspace: workspace.id, conversation: run.id)
        let root = Color.clear.frame(width: 980, height: 800).sheet(isPresented: .constant(true)) {
            RuntimeSidebarChat(destination: destination)
        }
        let window = NSWindow(contentViewController: NSHostingController(rootView: root))
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXRoleAttribute as CFString, &role)
        let deadline = ContinuousClock.now + .seconds(5)
        while !host.fetched.contains(run.id), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        let sheet = try XCTUnwrap(window.attachedSheet)
        let content = try XCTUnwrap(sheet.contentView)
        sheet.setContentSize(.init(width: 740, height: 660))
        try await Task.sleep(for: .milliseconds(450))
        try captureRuntimeScreenshot(content.superview ?? content, name: "Runtime project approval")
        sheet.setContentSize(.init(width: 560, height: 480))
        try await Task.sleep(for: .milliseconds(300))
        try captureRuntimeScreenshot(content.superview ?? content, name: "Runtime project compact")
        func button(_ title: String) throws -> AnyObject {
            var nodes: [AnyObject] = [sheet]
            while let node = nodes.popLast() {
                if node.accessibilityRole?() == .button,
                   node.accessibilityTitle?() == title || node.accessibilityLabel?() == title { return node }
                nodes.append(contentsOf: (node.accessibilityChildren?() ?? []).map { $0 as AnyObject })
            }
            throw RuntimeFailure("Missing button: \(title)")
        }
        let close = try XCTUnwrap(button("Close").accessibilityFrame?())
        let files = try XCTUnwrap(button("Files").accessibilityFrame?())
        let changes = try XCTUnwrap(button("Changes").accessibilityFrame?())
        let allow = try button("Allow Once")
        let frame = try XCTUnwrap(allow.accessibilityFrame?())
        let deny = try XCTUnwrap(button("Deny").accessibilityFrame?())
        XCTAssertLessThan(sheet.frame.maxY - close.midY, 56)
        XCTAssertEqual(files.midY, close.midY, accuracy: 2)
        XCTAssertEqual(changes.midY, close.midY, accuracy: 2)
        XCTAssertTrue(sheet.frame.contains(frame) && sheet.frame.contains(deny))
        XCTAssertEqual(frame.midY, deny.midY, accuracy: 2)
        XCTAssertTrue(host.decisions.isEmpty)
        XCTAssertEqual(allow.accessibilityPerformPress?(), true)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(host.decisions.count, 1)
        XCTAssertEqual(host.decisions.first?.run, run.id)
        XCTAssertEqual(host.decisions.first?.approval, approval.id)
        XCTAssertEqual(host.decisions.first?.allow, true)
    }

    func captureRuntimeView(_ content: some View, name: String) async throws {
        let controller = NSHostingController(rootView: content)
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(450))
        try captureRuntimeScreenshot(controller.view, name: name)
    }

    private func captureRuntimeScreenshot(_ view: NSView, name: String) throws {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 6_000)
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
