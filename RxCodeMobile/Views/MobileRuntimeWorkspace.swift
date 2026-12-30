import RuntimeProtocol
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

/// Keep the Mac mirror, cloud boards and navigation alive beneath this presentation.
struct MobileRuntimeWorkspace: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var state: MobileAppState
    @State private var minimumLoadingTimeElapsed: Bool
    @State private var retrying = false
    @State private var showingSettings = false

    init(_ machine: RemoteAgents.Machine) {
        self.init(session: PairedRuntimeSession(machine))
    }

    init(session: PairedRuntimeSession) {
        _state = State(initialValue: MobileAppState(runtimeSession: session))
        _minimumLoadingTimeElapsed = State(initialValue: session.hasLoaded)
    }

    var body: some View {
        if let session = state.runtimeSession {
            let ready = session.hasLoaded && minimumLoadingTimeElapsed
            ZStack {
                if ready {
                    RemoteWorkspaceView()
                        .workspaceReconnect(session.showsReconnectOverlay, name: session.machine.name,
                                            unavailable: !session.isOnline, retrying: retrying) {
                            MobileHaptics.buttonTap()
                            retry(session)
                        }
                } else {
                    SyncLoadingView(host: .runtime(
                        name: session.machine.name, error: retrying ? nil : session.error,
                        settings: { showingSettings = true }
                    )) {
                        retry(session)
                    }
                    .transition(.splashTransition)
                    .zIndex(1)
                }
            }
            .animation(.easeInOut(duration: 0.5), value: ready)
            .task {
                guard !minimumLoadingTimeElapsed else { return }
                do { try await Task.sleep(for: SyncLoadingView.minimumDuration) }
                catch { return }
                minimumLoadingTimeElapsed = true
            }
            .sheet(isPresented: $showingSettings) {
                RemoteRuntimeSettings(session.machine).mobileSheetPresentation([.large])
            }
            .environmentObject(state)
            .environment(\.isTaskSyncSuspended, false)
            .environment(\.closeRemoteWorkspace, { dismiss() })
            .environment(\.viewMacScreen, nil)
            .onChange(of: session.isPaired, initial: true) { _, paired in
                if !paired { dismiss() }
            }
            .onChange(of: session.revision, initial: true) { _, _ in
                state.applyRuntimeProjects(session)
            }
            .onChange(of: session.status?.allows(.taskBoards)) { _, _ in
                state.applyRuntimeProjects(session)
            }
            .onChange(of: session.status?.allows(.conversations)) { _, _ in
                state.applyRuntimeProjects(session)
            }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                while !Task.isCancelled, session.isPaired {
                    await session.refresh()
                    let active = session.runs.contains { $0.phase.active }
                    do {
                        try await Task.sleep(for: .seconds(active || session.error != nil ? 5 : 20))
                    } catch { return }
                }
            }
        }
    }

    private func retry(_ session: PairedRuntimeSession) {
        guard !retrying else { return }
        retrying = true
        Task {
            await session.refresh()
            retrying = false
            if session.error == nil { MobileHaptics.connected() }
            else { MobileHaptics.connectionError() }
        }
    }
}

extension MobileAppState {
    /// Use the same project and thread indexes that drive the paired Mac sidebar.
    func applyRuntimeProjects(_ session: PairedRuntimeSession) {
        guard runtimeSession === session else { return }
        let folders = session.folders
        let projects = folders.map {
            Project(id: $0.id, name: URL(filePath: $0.path).lastPathComponent, path: $0.path)
        }
        if self.projects != projects { self.projects = projects }
        let branches = Dictionary(uniqueKeysWithValues: folders.compactMap { folder in
            folder.branch.map { (folder.id, $0) }
        })
        if projectBranches != branches { projectBranches = branches }
        let projectIDs = Set(projects.map(\.id))
        let readableBoards = session.status?.allows(.taskBoards) == true ? projectIDs : []
        for (id, call) in runtimeTaskCalls where !readableBoards.contains(id) {
            call.task.cancel()
        }
        for id in taskBoardsByProject.keys.filter({ !readableBoards.contains($0) }) {
            taskBoardsByProject[id] = nil
            runtimeTaskRevisions[id] = nil
        }
        let conversations = session.status?.allows(.conversations) == true && session.isPaired
            ? session.conversationSummaries.filter { $0.latest.submission.workspace.map(projectIDs.contains) == true }
            : []
        let summaries = conversations.compactMap { conversation -> SessionSummary? in
            let run = conversation.latest
            guard let project = run.submission.workspace else { return nil }
            let submission = run.submission
            let model = RemoteAgentSelection(machineID: session.machine.id, client: submission.provider, model: submission.model)
            return SessionSummary(
                id: conversation.id.uuidString, projectId: project, title: conversation.title,
                updatedAt: run.created, isPinned: false, isArchived: false, isStreaming: run.phase.active,
                attention: run.phase == .waiting ? .permission : nil,
                hasUncheckedCompletion: run.phase == .completed && session.isUnread(conversation),
                isInterrupted: run.phase == .interrupted || run.phase == .failed,
                threadLabel: submission.provider.name,
                chatModel: .init(provider: .remote, model: model.id)
            )
        }
        if sessions != summaries { sessions = summaries }
        let visible = Set(conversations.map(\.id))
        for (key, chat) in runtimeChats {
            if !visible.contains(key) || !chat.hasAccess {
                chat.revoke()
                runtimeChats[key] = nil
            } else if !chat.queue.isEmpty {
                // A queue must still advance after navigating back to the sidebar.
                Task { await chat.refresh(markRead: false) }
            }
        }
        // A briefing caches the response to a particular run. Only navigation
        // maps that run to the stable identity of the enclosing conversation.
        applyRuntimeBriefingThreads(conversations.compactMap(\.latest.briefingThread))
    }
}

extension PairedRuntimeSession {
    var showsReconnectOverlay: Bool { RemoteAgents.showsReconnectStatus && error != nil }

    func projectConversation(for id: UUID) -> RuntimeConversation? {
        guard isPaired, status?.allows(.conversations) == true else { return nil }
        return conversationSummaries.first {
            $0.latest.submission.workspace != nil && $0.contains(id)
        }
    }
}
