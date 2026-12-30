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

    func captureRuntimeView(_ content: some View, name: String) async throws {
        let controller = NSHostingController(rootView: content)
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(450))
        let view = controller.view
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
