import RuntimeProtocol
@testable import RxCodeChatKit
import RxCodeCore
@testable import RxCodeMobile
import RxCodeSync
import SwiftUI
import ViewInspector
import XCTest

@MainActor
final class MobileRuntimeWorkspaceTests: XCTestCase {
    private let folder = RuntimeWorkspace(id: UUID(), path: "/home/dev/workspaces/Atlas", branch: "main",
                                          revision: nil, dirty: false)
    private let machine = RemoteAgents.Machine(id: "linux", name: "Build Server", isConnected: true)

    private func makeSession(permissions: Set<RuntimePermission> = RuntimePermission.invited,
                             phase: RuntimeRun.Phase = .completed,
                             connected: @escaping () -> Bool = { true },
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
            capabilities: [.projects, .modifyProjects, .conversations, .taskBoards, .modifyTaskBoards, .approvals, .permissionModes])
        directory.updateStatus(status, on: host, route: "Direct")
        let folder = folder
        var turn = RuntimeRun(submission: .init(workspace: folder.id, provider: .codex, prompt: "Check the offline search index"))
        turn.phase = phase
        if phase == .waiting {
            turn.pending = .init(detail: "swift test --filter OfflineSearch", expires: .now.addingTimeInterval(600))
        }
        turn.session = "index"
        var history = [turn]
        return PairedRuntimeSession(machine: machine, directory: directory) { command in
            guard connected() else { throw URLError(.networkConnectionLost) }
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
            case .decide(let id, let approval, let allow):
                guard let index = history.firstIndex(where: { $0.id == id }),
                      history[index].pending?.id == approval else { throw RuntimeFailure("Already answered") }
                history[index].pending = nil
                history[index].phase = allow ? .completed : .interrupted
            case .interrupt(let id):
                let index = try XCTUnwrap(history.firstIndex { $0.id == id })
                history[index].pending = nil
                history[index].phase = .interrupted
            case .fetch(let id, let offset):
                var run = try XCTUnwrap(history.first { $0.id == id })
                if offset == 0 {
                    let message = phase == .completed ? "Offline search now indexes local notes. **All 18 tests passed.**"
                        : "I found a missing index. I’ll check the **offline search** tests."
                    run.events = [.init(id: 1, kind: .text, text: message)]
                }
                reply.runs = [run]
            default: XCTFail("Unexpected runtime call")
            }
            return reply
        }
    }

    func testDeletedPromptSurvivesRuntimeRefreshWithoutChangingTheRun() async throws {
        let session = try makeSession()
        await session.refresh()
        let conversation = try XCTUnwrap(session.conversationSummaries.first)
        let chat = MobileRuntimeChatSource(session: session, workspaceID: folder.id, conversation: conversation)
        await chat.refresh()
        let prompt = try XCTUnwrap(chat.messages.first)
        let reply = try XCTUnwrap(chat.messages.last)
        XCTAssertTrue(chat.canDeleteSentMessages)
        try session.promptDeletions.delete(prompt.id)
        await chat.refresh()
        XCTAssertEqual(chat.displayedMessages(agentConversation: false), [reply])
        XCTAssertEqual(chat.displayedMessages(agentConversation: true), [reply])
        XCTAssertEqual(chat.messages, [prompt, reply])
        XCTAssertTrue(chat.canSend)

        var restricted = try XCTUnwrap(session.status)
        restricted.capabilities?.remove(RuntimeCapability.conversations.rawValue)
        session.directory.updateStatus(restricted, on: try XCTUnwrap(session.host), route: "Direct")
        XCTAssertFalse(chat.canDeleteSentMessages)
        XCTAssertTrue(session.promptDeletions.ids.isEmpty)
        XCTAssertThrowsError(try session.promptDeletions.delete(prompt.id))
    }

    func testNewThreadTargetsOnlySelectedProjectAndModel() async throws {
        var submissions: [RuntimeSubmission] = []
        let session = try makeSession(submit: { message in
            submissions.append(message)
            return RuntimeRun(submission: message)
        })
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

    func testTaskUsesAutoUnlessAskWasSelectedAndSupported() async throws {
        var submissions: [RuntimeSubmission] = []
        let session = try makeSession(submit: { message in
            submissions.append(message)
            return RuntimeRun(submission: message)
        })
        await session.refresh()
        var task = ProjectTask(projectId: folder.id, title: "Review changes", status: .pending)
        for mode in [PermissionMode.auto, .default, .default] {
            task.agent.permissionMode = mode
            if submissions.count == 2 {
                var legacy = try XCTUnwrap(session.status)
                legacy.capabilities?.remove(RuntimeCapability.permissionModes.rawValue)
                session.directory.updateStatus(legacy, on: try XCTUnwrap(session.host), route: "Direct")
            }
            let chat = MobileRuntimeChatSource(session: session, workspaceID: folder.id, conversation: nil, task: task)
            let sent = await chat.send(task.title)
            XCTAssertTrue(sent)
        }
        XCTAssertEqual(submissions.map(\.permissionMode), [nil, .ask, nil])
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

    func testFollowUpKeepsOneSidebarSelectionAndBothRunLinks() async throws {
        let session = try makeSession()
        await session.refresh()
        let state = MobileAppState(runtimeSession: session)
        state.applyRuntimeProjects(session)
        let original = try XCTUnwrap(state.sessions.first)
        let first = try XCTUnwrap(session.conversations.first)
        let message = RuntimeSubmission(workspace: folder.id, parent: first.id, provider: .codex,
                                        model: "example::variant", prompt: "Repeat the check")
        let reply = try await session.request(.submit(message))
        let latest = try XCTUnwrap(reply.runs?.first)
        XCTAssertNotEqual(first.id, latest.id)
        await session.refresh()
        state.applyRuntimeProjects(session)
        XCTAssertEqual(state.sessions.map(\.id), [original.id])
        XCTAssertEqual(state.sessions.first?.title, original.title)
        XCTAssertEqual(state.sessions.first?.chatModel?.model, "linux::codex::example::variant")
        XCTAssertTrue(state.sessions.first?.isStreaming == true)
        XCTAssertEqual(session.projectConversation(for: first.id)?.latest.id, latest.id)
        XCTAssertEqual(session.projectConversation(for: latest.id)?.id.uuidString, original.id)
        var reduced = try XCTUnwrap(session.status)
        reduced.capabilities?.remove(RuntimeCapability.conversations.rawValue)
        session.directory.updateStatus(reduced, on: try XCTUnwrap(session.host), route: "Direct")
        state.applyRuntimeProjects(session)
        XCTAssertTrue(state.sessions.isEmpty)
        XCTAssertNil(session.projectConversation(for: first.id))
        XCTAssertTrue(state.threadSummaries.isEmpty)
    }

    func testRuntimeChatQueuesWithoutInterruptingAndAnswersApprovalOnce() async throws {
        var submissions: [RuntimeSubmission] = []
        let session = try makeSession(phase: .waiting, submit: { message in
            submissions.append(message)
            return RuntimeRun(submission: message)
        })
        await session.refresh()
        let thread = try XCTUnwrap(session.conversationSummaries.first)
        let chat = MobileRuntimeChatSource(session: session, workspaceID: folder.id, conversation: thread)
        await chat.refresh()
        XCTAssertEqual(chat.messages.map(\.role), [.user, .assistant])
        let approval = try XCTUnwrap(chat.permissions.first)
        XCTAssertNil(approval.permission?.alwaysAllowLabel)
        chat.draft = "Repeat"
        let sent = await chat.send(chat.draft)
        XCTAssertTrue(sent)
        XCTAssertTrue(submissions.isEmpty)
        XCTAssertTrue(chat.draft.isEmpty)
        let queued = try XCTUnwrap(chat.queue.first)
        try await chat.editQueued(queued.id, text: "Repeat the test", interrupt: false)
        try await chat.decide(approval.id, decision: .allowOnce)
        XCTAssertEqual(submissions.count, 1)
        XCTAssertEqual(submissions.first?.parent, thread.latest.id)
        XCTAssertEqual(submissions.first?.prompt, "Repeat the test")
        XCTAssertTrue(chat.queue.isEmpty)
        XCTAssertTrue(chat.permissions.isEmpty)
        do {
            try await chat.decide(approval.id, decision: .deny)
            XCTFail("Delivered an obsolete approval")
        } catch is RuntimeFailure {}
        await chat.stop()
        XCTAssertEqual(chat.latest?.phase, .interrupted)
    }

    func testJSONUIRuntimeCardKeepsEvenAnIdenticalDraft() async throws {
        var submissions: [RuntimeSubmission] = []
        let session = try makeSession(submit: { message in
            submissions.append(message)
            return RuntimeRun(submission: message)
        })
        await session.refresh()
        let thread = try XCTUnwrap(session.conversationSummaries.first)
        let chat = MobileRuntimeChatSource(session: session, workspaceID: folder.id, conversation: thread)
        await chat.refresh()
        let parent = try XCTUnwrap(chat.latest)
        chat.draft = "Check again"
        let message = try XCTUnwrap(JSONUIChatMessage(["type": "send_message", "text": "Check again"]))
        let delivery = try chat.cardHost(message)
        let request = UUID()
        try await delivery.send(request)
        XCTAssertEqual(submissions.map(\.id), [request])
        XCTAssertEqual(submissions.first?.parent, parent.id)
        XCTAssertEqual(chat.draft, "Check again")
        chat.revoke()
        do {
            try await delivery.send(UUID())
            XCTFail("A revoked chat must reject card sends")
        } catch JSONUIChatError.stale {}
        XCTAssertEqual(submissions.count, 1)
    }

    func testRuntimeRetryKeepsIdentityDraftAndHostScope() async throws {
        var submissions: [RuntimeSubmission] = []
        let session = try makeSession(submit: { message in
            submissions.append(message)
            if submissions.count == 1 { throw URLError(.timedOut) }
            return RuntimeRun(submission: message)
        })
        await session.refresh()
        let thread = try XCTUnwrap(session.conversationSummaries.first)
        let state = MobileAppState(runtimeSession: session)
        let chat = MobileRuntimeChatSource(session: session, workspaceID: folder.id, conversation: thread)
        state.runtimeChats[thread.id] = chat
        await chat.refresh()
        chat.chooseModel("another-host::codex::")
        XCTAssertEqual(chat.selection?.machineID, machine.id)
        chat.draft = "Review changes"
        let sent = await chat.send(chat.draft)
        XCTAssertFalse(sent)
        XCTAssertEqual(chat.draft, "Review changes")
        XCTAssertNotNil(chat.retry)
        chat.draft = "Next message"
        let retry = await chat.retryDelivery()
        XCTAssertTrue(retry)
        XCTAssertEqual(submissions.count, 2)
        XCTAssertEqual(submissions.first, submissions.last)
        XCTAssertEqual(chat.draft, "Next message")
        XCTAssertFalse(state.isPaired)
        var status = try XCTUnwrap(session.status)
        status.capabilities?.remove(RuntimeCapability.conversations.rawValue)
        session.directory.updateStatus(status, on: try XCTUnwrap(session.host), route: "Direct")
        state.applyRuntimeProjects(session)
        XCTAssertTrue(state.runtimeChats.isEmpty)
        XCTAssertTrue(chat.messages.isEmpty)
        XCTAssertTrue(chat.draft.isEmpty)
        XCTAssertFalse(chat.canSend)
    }

    func testLongRuntimeChatKeepsAnchorsAndReloadsStaleSubmissionWithoutLosingDraft() async throws {
        let session = try makeSession(submit: { message in
            if message.prompt == "Stale" { throw RuntimeFailure("The conversation changed.") }
            var run = RuntimeRun(submission: message)
            run.phase = .completed
            run.session = "index"
            return run
        })
        await session.refresh()
        let first = try XCTUnwrap(session.conversations.first)
        var parent = first.id
        for index in 1...55 {
            let message = RuntimeSubmission(workspace: folder.id, parent: parent, provider: .codex, prompt: "Check \(index)")
            let result = try await session.request(.submit(message))
            parent = try XCTUnwrap(result.runs?.first?.id)
        }
        let thread = try XCTUnwrap(session.projectConversation(for: parent))
        let chat = MobileRuntimeChatSource(session: session, workspaceID: folder.id, conversation: thread)
        await chat.refresh()
        let anchor = try XCTUnwrap(chat.messages.first?.id)
        XCTAssertTrue(chat.hasMore)
        for _ in 0..<3 { await chat.loadMore() }
        XCTAssertFalse(chat.hasMore)
        XCTAssertEqual(chat.messages.count, 112)
        XCTAssertEqual(chat.messages.first?.id, first.submission.id)
        XCTAssertEqual(chat.messages.filter { $0.id == anchor }.count, 1)
        let next = RuntimeSubmission(workspace: folder.id, parent: parent, provider: .codex, prompt: "From another device")
        let result = try await session.request(.submit(next))
        chat.draft = "Stale"
        let sent = await chat.send(chat.draft)
        XCTAssertFalse(sent)
        XCTAssertNil(chat.retry)
        XCTAssertEqual(chat.draft, "Stale")
        XCTAssertEqual(chat.latest?.id, result.runs?.first?.id)
        XCTAssertEqual(chat.messages.count, 114)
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

    func testPairingProgressKeepsConfirmationAndCancel() throws {
        for step in [MobilePairingOverlay.Step.mac, .runtime(code: nil), .runtime(code: "012345")] {
            var cancelled = false
            let overlay = MobilePairingOverlay(step: step) { cancelled = true }
            let view = try overlay.inspect()
            XCTAssertEqual(view.findAll(ViewType.ProgressView.self).count, 1)
            if case .runtime(let code?) = step {
                XCTAssertEqual(try view.find(text: code).string(), code)
            }
            try view.find(button: "Cancel").tap()
            XCTAssertTrue(cancelled)
        }
    }

    func testRuntimeLoadingAndFailureUseSharedConnectionScreen() async throws {
        var online = false
        let session = try makeSession(connected: { online })
        let loading = try MobileRuntimeWorkspace(session: session).inspect().find(SyncLoadingView.self)
        XCTAssertEqual(try loading.actualView().host.name, machine.name)
        XCTAssertNil(try loading.actualView().host.failure)

        await session.refresh()
        let failed = try MobileRuntimeWorkspace(session: session).inspect().find(SyncLoadingView.self).actualView()
        let failure = try XCTUnwrap(failed.host.failure)
        XCTAssertEqual(try failure.detail.inspect().text().string(), session.error)
        online = true
        failed.onRetry()
        for _ in 0..<50 {
            if session.hasLoaded { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(session.hasLoaded)
        XCTAssertNil(session.error)
    }

    func testRuntimeReconnectKeepsDraftAndRecoversWithoutPhonePrompts() async throws {
        var online = true
        let session = try makeSession(connected: { online })
        await session.refresh()
        let thread = try XCTUnwrap(session.conversationSummaries.first)
        let chat = MobileRuntimeChatSource(session: session, workspaceID: folder.id, conversation: thread)
        await chat.refresh()
        let messages = chat.messages
        chat.draft = "Check the search filters"

        online = false
        await session.refresh()
        await chat.refresh()
        XCTAssertNotNil(session.error)
        XCTAssertTrue(chat.offline)
        XCTAssertFalse(chat.canSend)
        let showsStatus = UIDevice.current.userInterfaceIdiom != .phone
        XCTAssertEqual(session.showsReconnectOverlay, showsStatus)
        let status = try MobileRuntimeChatStatus(chat: chat).inspect()
        XCTAssertEqual(status.findAll(ViewType.Label.self).count, showsStatus ? 1 : 0)
        XCTAssertEqual(chat.messages, messages)

        online = true
        await session.refresh()
        await chat.refresh()
        XCTAssertFalse(session.showsReconnectOverlay)
        XCTAssertTrue(chat.canSend)
        XCTAssertEqual(chat.draft, "Check the search filters")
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
        func composer(in view: UIView) -> MentionChipTextView? {
            if let field = view as? MentionChipTextView { return field }
            for child in view.subviews {
                if let editor = composer(in: child) { return editor }
            }
            return nil
        }
        func capture(_ name: String, draft: String? = nil, @ViewBuilder _ content: () -> some View) async throws {
            window.rootViewController = UIHostingController(rootView: content()
                .environmentObject(state).environment(cloud).environment(\.scenePhase, .active)
                .environment(\.closeRemoteWorkspace, {}))
            window.makeKeyAndVisible()
            try await Task.sleep(for: .milliseconds(900))
            if let draft {
                let field = try XCTUnwrap(composer(in: window))
                field.text = draft
                field.delegate?.textViewDidChange?(field)
                try await Task.sleep(for: .milliseconds(350))
                XCTAssertEqual(field.text, draft)
            }
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        let desktop = PairedDesktop(pubkeyHex: "mac", displayName: "MacBook Pro", pairedAt: .now)
        try await capture("Mac connection") {
            SyncLoadingView(host: .mac(desktops: [desktop], activeID: desktop.id, timedOut: false, select: { _ in })) {}
        }
        let connecting = try makeSession()
        try await capture("Runtime connection") { MobileRuntimeWorkspace(session: connecting) }
        let unavailable = try makeSession(connected: { false })
        try await capture("Runtime unavailable") { MobileRuntimeWorkspace(session: unavailable) }
        try await capture("Mac approval") { MobilePairingOverlay(step: .mac) {} }
        try await capture("Runtime approval") { MobilePairingOverlay(step: .runtime(code: "012345")) {} }
        try await capture("Workspace") { MobileRuntimeWorkspace(session: session) }
        let current = try XCTUnwrap(session.conversationSummaries.first)
        let mac = MobileAppState()
        mac.sessions = state.sessions
        mac.projects = state.projects
        let draftID = MobileDraftSessionID.make(projectID: folder.id)
        try await capture("Runtime empty") {
            NavigationStack { MobileRuntimeChatDestination(session: session, workspaceID: folder.id) }
        }
        try await capture("Mac empty") {
            NavigationStack { MobileChatView(sessionID: draftID) }.environmentObject(mac)
        }
        try await capture("Runtime loading") {
            NavigationStack { MobileRuntimeChatDestination(session: session, runID: current.id) }
                .environment(\.scenePhase, .inactive)
        }
        try await capture("Mac loading") {
            NavigationStack { MobileChatView(sessionID: current.id.uuidString) }.environmentObject(mac)
        }
        try await capture("Runtime project chat") {
            NavigationStack { MobileRuntimeChatDestination(session: session, runID: current.id) }
        }
        XCTAssertEqual(state.runtimeChats[current.id]?.messages.count, 2)
        let history = try await session.history(for: current.id)
        mac.messagesBySession[current.id.uuidString] = history.flatMap(\.projectMessages)
        try await capture("Mac project chat") {
            NavigationStack { MobileChatView(sessionID: current.id.uuidString) }.environmentObject(mac)
        }
        for phase in [RuntimeRun.Phase.running, .waiting, .interrupted] {
            let runtime = try makeSession(phase: phase)
            await runtime.refresh()
            let workspace = MobileAppState(runtimeSession: runtime)
            workspace.applyRuntimeProjects(runtime)
            let id = try XCTUnwrap(runtime.conversationSummaries.first?.id)
            try await capture("Runtime \(phase.rawValue)") {
                NavigationStack { MobileRuntimeChatDestination(session: runtime, runID: id) }.environmentObject(workspace)
            }
            let source = try XCTUnwrap(workspace.runtimeChats[id])
            XCTAssertEqual(source.latest?.phase, phase)
            mac.sessions = workspace.sessions
            mac.messagesBySession[id.uuidString] = source.messages
            mac.pendingConfirmations = source.permissions
            try await capture("Mac \(phase.rawValue)") {
                NavigationStack { MobileChatView(sessionID: id.uuidString) }.environmentObject(mac)
            }
        }
        var online = true
        let reconnect = try makeSession(connected: { online })
        await reconnect.refresh()
        let workspace = MobileAppState(runtimeSession: reconnect)
        workspace.applyRuntimeProjects(reconnect)
        let thread = try XCTUnwrap(reconnect.conversationSummaries.first)
        let source = MobileRuntimeChatSource(session: reconnect, workspaceID: folder.id, conversation: thread)
        workspace.runtimeChats[thread.id] = source
        await source.refresh()
        source.draft = "Check the search filters"
        mac.sessions = workspace.sessions
        mac.messagesBySession[thread.id.uuidString] = source.messages
        mac.pendingConfirmations = []
        for connected in [false, true] {
            online = connected
            await reconnect.refresh()
            try await capture(connected ? "Runtime resumed" : "Runtime offline") {
                NavigationStack {
                    MobileRuntimeChatDestination(session: reconnect, runID: thread.id)
                        .toolbar { RemoteWorkspaceCloseToolbar(regularWidthOnly: true) }
                }
                .environmentObject(workspace)
                .workspaceReconnect(reconnect.showsReconnectOverlay, name: reconnect.machine.name, unavailable: true, retrying: false) {}
            }
            XCTAssertEqual(source.offline, !connected)
            XCTAssertEqual(source.draft, "Check the search filters")
            mac.connectionState = connected ? .connected : .disconnected
            try await capture(connected ? "Mac resumed" : "Mac offline", draft: source.draft) {
                NavigationStack {
                    MobileChatView(sessionID: thread.id.uuidString)
                        .toolbar { RemoteWorkspaceCloseToolbar(regularWidthOnly: true) }
                }
                .environmentObject(mac)
                .workspaceReconnect(!connected, name: "Mac", unavailable: true, retrying: false) {}
            }
        }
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

extension MobileRuntimeWorkspaceTests {
    func testAddProjectSurvivesPageAndSizeClassChanges() async throws {
        let session = try makeSession()
        await session.refresh()
        let state = MobileAppState(runtimeSession: session)
        state.applyRuntimeProjects(session)
        try await state.loadTaskBoard(projectID: folder.id)
        let thread = try XCTUnwrap(session.conversationSummaries.first)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        let host = UIHostingController(rootView: RemoteWorkspaceView(addingRuntimeProject: true)
            .environmentObject(state)
            .environment(MobileCloudState())
            .environment(\.scenePhase, .active)
            .environment(\.runtimeFlowcyProjects, ProjectFixture()))
        window.rootViewController = host
        window.makeKeyAndVisible()
        try await Task.sleep(for: .seconds(1))
        let sheet = try XCTUnwrap(host.presentedViewController)
        func find<T: UIView>(_ type: T.Type, in parent: UIView) -> T? {
            if let view = parent as? T { return view }
            for child in parent.subviews {
                if let view = find(type, in: child) { return view }
            }
            return nil
        }
        func capture(_ name: String) {
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        let source = try XCTUnwrap(find(UISegmentedControl.self, in: sheet.view))
        XCTAssertEqual(source.numberOfSegments, 3)
        XCTAssertEqual(source.selectedSegmentIndex, 0)
        capture("Flowcy projects")
        let list = try XCTUnwrap(find(UICollectionView.self, in: sheet.view))
        XCTAssertTrue((0..<list.numberOfSections).contains { list.numberOfItems(inSection: $0) == 3 })
        source.selectedSegmentIndex = 1
        source.sendActions(for: .valueChanged)
        try await Task.sleep(for: .milliseconds(400))
        let field = try XCTUnwrap(find(UITextField.self, in: sheet.view))
        XCTAssertEqual(field.placeholder, "HTTPS or SSH URL")
        field.text = "git@git.example:team/demo.git"
        field.sendActions(for: .editingChanged)
        let form = try XCTUnwrap(find(UICollectionView.self, in: sheet.view))
        let name = try XCTUnwrap(form.visibleCells.compactMap { find(UITextField.self, in: $0) }
            .first { $0.placeholder == "Folder name" })
        name.text = "demo"
        name.sendActions(for: .editingChanged)
        state.pendingDeepLink = MobileDeepLink(sessionID: thread.id.uuidString, projectID: folder.id)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(state.pendingDeepLink)
        if UIDevice.current.userInterfaceIdiom == .pad {
            host.traitOverrides.horizontalSizeClass = .compact
            try await Task.sleep(for: .milliseconds(500))
            host.traitOverrides.horizontalSizeClass = .regular
            try await Task.sleep(for: .milliseconds(500))
        }
        XCTAssertTrue(host.presentedViewController === sheet)
        XCTAssertEqual(find(UISegmentedControl.self, in: sheet.view)?.selectedSegmentIndex, 1)
        XCTAssertEqual(find(UITextField.self, in: sheet.view)?.text, "git@git.example:team/demo.git")
        capture("Clone after navigation")
    }
}

@MainActor
private final class ProjectFixture: RuntimeFlowcyProjects {
    let projects = [
        CloudProject(id: "one", name: "Design Studio", repositoryFullName: "studio/design-ios"),
        CloudProject(id: "two", name: "Atlas API", repositoryFullName: "atlas/server"),
        CloudProject(id: "three", name: "Release Tools", repositoryFullName: "studio/release-tools"),
        CloudProject(id: "four", name: "Unlinked")
    ]
    func refreshProjects() async throws {}
}

extension RuntimeVisualTests {
    func testSelectFlowcyRepository() async throws {
        let cloud = ProjectFixture()
        let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")
        let repo = try XCTUnwrap(RuntimeRepository(cloud.projects[0]))
        var draft = RuntimeProjectDraft(source: .flowcy)
        let picker = RuntimeAddProject(draft: Binding(get: { draft }, set: { draft = $0 }),
                                       project: nil, machineName: machine.name)
        try picker.repositoryButton(repo).inspect().button().tap()
        XCTAssertEqual(draft.flowcyFolder, "design-ios")
        let id = UUID()
        guard case .clone(id, "https://github.com/studio/design-ios.git", "design-ios", nil, nil, "one") =
                draft.command(id: id) else { return XCTFail("Unexpected Flowcy clone request") }

        let link = RuntimeLink(machine: machine, project: nil, draft: draft)
        try await capture("Add Flowcy project", delay: .seconds(1), view:
            Color.clear.sheet(isPresented: .constant(true)) { link }
                .environment(\.runtimeFlowcyProjects, cloud),
            verify: { window in
                XCTAssertNotNil(window.rootViewController?.presentedViewController)
            })
    }
}
