import RuntimeProtocol
@testable import RxCodeChatKit
import RxCodeCore
@testable import RxCodeMobile
import RxCodeSync
import SwiftUI
import XCTest

@MainActor
final class MobileRuntimeWorkspaceTests: XCTestCase {
    private let folder = RuntimeWorkspace(id: UUID(), path: "/home/dev/workspaces/Atlas", branch: "main",
                                          revision: nil, dirty: false)
    private let machine = RemoteAgents.Machine(id: "linux", name: "Build Server", isConnected: true)

    private func makeSession(permissions: Set<RuntimePermission> = RuntimePermission.invited,
                             submit: @escaping (RuntimeSubmission) throws -> RuntimeRun = { RuntimeRun(submission: $0) })
        throws -> PairedRuntimeSession {
        let suite = "MobileRuntimeWorkspace.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = RuntimeDirectory(defaults: defaults)
        let host = ExecutionMachine(id: machine.id, direct: nil, relay: nil, name: machine.name)
        try directory.recordContact(with: host, hostName: host.name)
        let status = RuntimeStatus(name: host.name, system: "Linux", architecture: "arm64", version: "1",
            cores: 4, memory: 0, uptime: 0, availableDisk: nil, active: 0, pending: 0,
            installed: [.codex, .claude, .acp("gemini")], permissions: permissions, lingers: true,
            capabilities: [.projects, .modifyProjects, .conversations, .taskBoards, .modifyTaskBoards])
        directory.updateStatus(status, on: host, route: "Direct")
        let folder = folder
        var turn = RuntimeRun(submission: .init(workspace: folder.id, provider: .codex, prompt: "Check the offline search index"))
        turn.phase = .completed
        turn.session = "index"
        var history = [turn]
        return PairedRuntimeSession(machine: machine, directory: directory) { command in
            var reply = RuntimeReply()
            switch command {
            case .status: reply.status = status
            case .workspaces: reply.workspaces = [folder]
            case .runs:
                XCTAssertTrue(permissions.contains(.execute))
                reply.runs = history
            case .taskBoard(let project):
                XCTAssertEqual(project, folder.id)
                reply.data = try JSONEncoder().encode(TaskBoard(tasks: [
                    ProjectTask(projectId: project, title: "Show recent searches", status: .backlog),
                    ProjectTask(projectId: project, title: "Support pinned notes", status: .backlog),
                    ProjectTask(projectId: project, title: "Add offline search filters", status: .pending),
                    ProjectTask(projectId: project, title: "Review sync conflicts", status: .inProgress),
                    ProjectTask(projectId: project, title: "Rebuild the search index", status: .done)
                ]))
                reply.revision = "1"
            case .submit(let message):
                let run = try submit(message)
                history.append(run)
                reply.runs = [run]
            case .fetch(let id, let offset):
                var run = try XCTUnwrap(history.first { $0.id == id })
                if offset == 0 {
                    run.events = [.init(id: 1, kind: .text, text: "Offline search now indexes local notes. **All 18 tests passed.**")]
                }
                reply.runs = [run]
            default: XCTFail("Unexpected runtime call")
            }
            return reply
        }
    }

    func testNewThreadTargetsOnlySelectedProjectAndModel() async throws {
        var submissions: [RuntimeSubmission] = []
        let session = try makeSession { message in
            submissions.append(message)
            return RuntimeRun(submission: message)
        }
        await session.refresh()
        let state = MobileAppState(runtimeSession: session)
        state.applyRuntimeProjects(session)
        XCTAssertEqual(state.projects.map(\.name), ["Atlas"])
        XCTAssertFalse(state.isPaired)
        XCTAssertEqual(session.modelSections.map(\.title), ["Codex", "Claude Code", "Gemini CLI"])
        let id = UUID()
        let run = try await session.startThread(id: id, workspaceID: folder.id, modelID: "linux::acp:gemini::gemini-pro",
                                                prompt: "Add a filter")
        state.applyRuntimeProjects(session)
        XCTAssertEqual(submissions, [.init(id: id, workspace: folder.id, provider: .acp("gemini"),
                                           model: "gemini-pro", prompt: "Add a filter")])
        XCTAssertEqual(state.sessions.first?.id, run.uuidString)
        XCTAssertEqual(state.sessions.first?.chatModel?.provider, .remote)
        XCTAssertTrue(state.sessions.first?.isStreaming == true)
        XCTAssertEqual(state.threadSummaries.count, 2)
        for (project, model) in [(folder.id, "other::codex::"), (folder.id, "linux::opencode::"), (UUID(), "linux::codex::")] {
            do {
                _ = try await session.startThread(id: UUID(), workspaceID: project, modelID: model, prompt: "Invalid")
                XCTFail("Invalid destination was accepted")
            } catch is RuntimeFailure {}
        }
        XCTAssertEqual(submissions.count, 1)
    }

    func testRestrictedRuntimeDoesNotReadOrSubmitThreadsOrReplaceMacState() async throws {
        let session = try makeSession(permissions: [.projects])
        await session.refresh()
        XCTAssertTrue(session.hasLoaded)
        XCTAssertFalse(session.canStartThread)
        XCTAssertTrue(session.modelSections.isEmpty)
        XCTAssertTrue(session.runs.isEmpty)
        let mac = MobileAppState()
        let local = Project(name: "On My Mac", path: "/work")
        mac.projects = [local]
        mac.applyRuntimeProjects(session)
        XCTAssertEqual(mac.projects, [local])
        do {
            _ = try await session.startThread(id: UUID(), workspaceID: folder.id, modelID: "linux::codex::", prompt: "Invalid")
            XCTFail("Read-only device submitted a thread")
        } catch is RuntimeFailure {}
    }

    func testLosingBoardAccessClearsCachedTasksAndKeepsThreads() async throws {
        let session = try makeSession()
        await session.refresh()
        let state = MobileAppState(runtimeSession: session)
        state.applyRuntimeProjects(session)
        try await state.loadTaskBoard(projectID: folder.id)
        XCTAssertFalse(state.taskBoard(for: folder.id).tasks.isEmpty)
        XCTAssertEqual(state.runtimeTaskRevisions[folder.id], "1")

        var reduced = try XCTUnwrap(session.status)
        reduced.capabilities?.remove(RuntimeCapability.taskBoards.rawValue)
        session.directory.updateStatus(reduced, on: try XCTUnwrap(session.host), route: "Direct")
        state.applyRuntimeProjects(session)
        XCTAssertTrue(state.taskBoardsByProject.isEmpty)
        XCTAssertTrue(state.runtimeTaskRevisions.isEmpty)
        XCTAssertFalse(state.sessions.isEmpty)
    }

    func testWorkspacePresentation() async throws {
        let session = try makeSession()
        await session.refresh()
        let state = MobileAppState(runtimeSession: session)
        state.applyRuntimeProjects(session)
        try await state.loadTaskBoard(projectID: folder.id)
        let group = try XCTUnwrap(state.briefingGroups.first)
        await state.loadRuntimeBriefing(for: group)
        XCTAssertTrue(state.branchBriefings.first?.briefing.contains("18 tests") == true)
        let cloud = MobileCloudState()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        func capture(_ name: String, @ViewBuilder _ content: () -> some View) async throws {
            window.rootViewController = UIHostingController(rootView: content()
                .environmentObject(state).environment(cloud).environment(\.closeRemoteWorkspace, {}))
            window.makeKeyAndVisible()
            try await Task.sleep(for: .milliseconds(900))
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        try await capture("Workspace") { MobileRuntimeWorkspace(session: session) }
        try await capture("Board") {
            NavigationStack(path: .constant([folder.id])) {
                MobileTasksDashboardView(onOpenChat: { _ in })
                    .navigationDestination(for: UUID.self) { id in
                        MobileTaskBoardView(projectID: id, isModal: false)
                    }
            }
        }
        try await capture("Briefing") {
            NavigationStack(path: .constant([group.key])) {
                MobileRuntimeBriefingView(session: session, onNewThread: { _ in }, onOpenRun: { _ in })
            }
        }
        try await capture("New Thread") {
            NavigationStack { SessionsList(projectID: folder.id, selected: .constant(nil), usesSelection: false) }
                .sheet(isPresented: .constant(true)) { NewThreadSheet(projectID: self.folder.id) { _ in } }
        }
    }
}
