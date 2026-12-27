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
    @State private var retrying = false
    @State private var showingSettings = false

    init(_ machine: RemoteAgents.Machine) {
        self.init(session: PairedRuntimeSession(machine))
    }

    init(session: PairedRuntimeSession) {
        _state = State(initialValue: MobileAppState(runtimeSession: session))
    }

    var body: some View {
        if let session = state.runtimeSession {
            Group {
                if session.hasLoaded {
                    RemoteWorkspaceView()
                        .overlay(alignment: .top) {
                            if session.error != nil {
                                MobileReconnectOverlay(desktopName: session.machine.name,
                                    isUnavailable: !session.isOnline, isRetrying: retrying) { retry(session) }
                                    .padding(.top, 6)
                            }
                        }
                } else {
                    NavigationStack {
                        Group {
                            if let message = session.error {
                                ContentUnavailableView {
                                    Label("Runtime Unavailable", systemImage: "network.slash")
                                } description: {
                                    Text(message)
                                } actions: {
                                    Button("Retry") { retry(session) }.disabled(retrying)
                                    Button("Settings") { showingSettings = true }
                                }
                            } else {
                                ProgressView("Connecting to \(session.machine.name)…")
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .toolbar { RemoteWorkspaceCloseToolbar() }
                    }
                }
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
        MobileHaptics.buttonTap()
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
        let conversations = session.conversations
        let summaries = conversations.compactMap { run -> SessionSummary? in
            guard let project = run.submission.workspace, projectIDs.contains(project) else { return nil }
            let submission = run.submission
            return SessionSummary(
                id: run.id.uuidString, projectId: project, title: String(submission.prompt.prefix(240)),
                updatedAt: run.created, isPinned: false, isArchived: false, isStreaming: run.phase.active,
                attention: run.phase == .waiting ? .permission : nil,
                isInterrupted: run.phase == .interrupted || run.phase == .failed,
                threadLabel: submission.provider.name,
                chatModel: .init(provider: .remote, model: submission.model ?? "default")
            )
        }
        if sessions != summaries { sessions = summaries }
        applyRuntimeBriefingThreads(conversations.compactMap(\.briefingThread))
    }
}
