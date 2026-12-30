import RuntimeProtocol
import RxCodeChatKit
import RxCodeCore
import SwiftUI

struct SidebarRun: Identifiable {
    enum Status: Equatable {
        case running, verifying, needsApproval, completedUnread, queued(Int)

        var queuePosition: Int? {
            if case .queued(let position) = self { return position }
            return nil
        }

        var title: LocalizedStringResource {
            switch self {
            case .running: "Running"
            case .queued(let position): "Queued #\(position)"
            case .verifying: "Verifying"
            case .needsApproval: "Needs approval"
            case .completedUnread: "Completed (unread)"
            }
        }
    }

    let id: String
    let projectName: String
    let projectID: UUID
    let title: String
    let isRemote: Bool
    let runtime: RuntimeSidebarDestination?
    let status: Status
    let progress: ChatTodoProgress?
}

extension AppState {
    func sidebarRuns(in window: WindowState, runtimeProjects: [DesktopRuntimeProject]? = nil) -> [SidebarRun] {
        var statuses: [String: SidebarRun.Status] = [:]
        for (key, activity) in sessionActivity where activity.isStreaming || activity.hasUncheckedCompletion {
            let id = resolveCurrentSessionId(key)
            if activity.isStreaming {
                statuses[id] = queuePosition(for: key).map(SidebarRun.Status.queued) ?? .running
            } else if statuses[id] == nil {
                statuses[id] = .completedUnread
            }
        }
        for id in debatingCodingPlanIDs {
            statuses[id] = queuePosition(for: id).map(SidebarRun.Status.queued) ?? .running
        }
        let approvals = window.pendingPermissions.compactMap(\.sessionId) + agentPrompts.confirmations.map(\.sessionKey)
        for key in approvals {
            statuses[resolveCurrentSessionId(key)] = .needsApproval
        }
        let remote = (runtimeProjects ?? core.runtimeHistory.projects).filter { project in
            project.session.isOnline && project.session.error == nil
                && project.threads.contains { $0.conversation.latest.phase.active }
        }
        guard !statuses.isEmpty || !remote.isEmpty else { return [] }

        let projectsByID = Dictionary(uniqueKeysWithValues: (projects + [globalChatProject]).map { ($0.id, $0) })
        let index = taskLinkedSessionIndex()
        var active = statuses.keys.flatMap { index.summaries(forSessionID: $0) }
        var destinations: [String: RuntimeSidebarDestination] = [:]
        for (workspace, sources) in Dictionary(grouping: remote, by: \.workspace.id) {
            // Use the same host and conversation matching as the project rows.
            // Locally streaming turns already have a live chat and queue state.
            let history = DesktopProjectHistory(project: workspace, local: allSessionSummaries,
                                               nativeIDs: remoteConversationIDs, threads: sources.flatMap(\.threads))
            for summary in history.summaries {
                guard let thread = history.remote[summary.id], thread.conversation.latest.phase.active,
                      statuses[summary.id] == nil || statuses[summary.id] == .completedUnread else { continue }
                if statuses[summary.id] == nil { active.append(summary) }
                statuses[summary.id] = thread.status == .awaitingPermission ? .needsApproval : .running
                destinations[summary.id] = .init(session: thread.session, workspace: workspace,
                                                 conversation: thread.conversation.id)
            }
        }

        // Route the single activity row to the participant needing attention.
        var selected: [UUID: ChatSession.Summary] = [:]
        for chat in active {
            guard let group = chat.benchmarkID else { continue }
            if let previous = selected[group] {
                let old = statuses[previous.id]
                let new = statuses[chat.id]
                if old == new {
                    if (previous.createdAt, previous.id) < (chat.createdAt, chat.id) { continue }
                } else if old == .needsApproval || new == .completedUnread { continue }
            }
            selected[group] = chat
        }
        return active.compactMap { summary -> SidebarRun? in
            if let group = summary.benchmarkID, selected[group]?.id != summary.id { return nil }
            let runtime = destinations[summary.id]
            guard let status = statuses[summary.id],
                  let projectName = projectsByID[summary.projectId]?.name
                    ?? runtime?.session.folders.first(where: { $0.id == summary.projectId })?.path else { return nil }
            let isCheck = summary.threadLabel == TaskCompletionCheckLabel.inProgress
            let ownerID = resolveCurrentSessionId((isCheck ? summary.parentThreadId : nil) ?? summary.id)
            let position = taskSessionIndex(for: summary.projectId).runs[ownerID]
            let task = position.flatMap { taskBoards[summary.projectId]?.tasks[$0] }
            let title = ChatSession.stripAttachmentMarkers(from: task?.title ?? summary.title)
            return SidebarRun(
                id: summary.id, projectName: projectName, projectID: summary.projectId,
                title: title.isEmpty ? ChatSession.defaultTitle : title,
                isRemote: runtime != nil || usesRemoteRuntime(summary), runtime: runtime,
                status: isCheck && status == .running ? .verifying : status,
                progress: todoProgress(forSessionId: summary.id)
            )
        }.sorted { lhs, rhs in
            if (lhs.status == .needsApproval) != (rhs.status == .needsApproval) { return lhs.status == .needsApproval }
            if (lhs.status == .completedUnread) != (rhs.status == .completedUnread) { return rhs.status == .completedUnread }
            if lhs.status.queuePosition != rhs.status.queuePosition {
                return (lhs.status.queuePosition ?? .max) < (rhs.status.queuePosition ?? .max)
            }
            let projectOrder = lhs.projectName.localizedStandardCompare(rhs.projectName)
            if projectOrder != .orderedSame { return projectOrder == .orderedAscending }
            let titleOrder = lhs.title.localizedStandardCompare(rhs.title)
            return titleOrder == .orderedSame ? lhs.id < rhs.id : titleOrder == .orderedAscending
        }
    }
}

struct SidebarActivitySection: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    let runtimeProjects: [DesktopRuntimeProject]
    let onOpenRuntime: (RuntimeSidebarDestination) -> Void
    @State private var showAll = false
    @State private var pendingRuntime: RuntimeSidebarDestination?
    @State private var isExpanded = true
    private let previewLimit = 3

    var body: some View {
        let runs = appState.sidebarRuns(in: windowState, runtimeProjects: runtimeProjects)
        VStack(spacing: 0) {
            if !runs.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Button {
                            isExpanded.toggle()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.bold))
                                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                                Text("Active now")
                                    .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
                                Text(runs.count, format: .number)
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(ClaudeTheme.accentText)
                                    .padding(.horizontal, 6)
                                    .background(ClaudeTheme.accentSubtle, in: Capsule())
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("sidebar-active-runs")
                        Spacer()
                        if runs.count > previewLimit {
                            Button("Show all") { showAll = true }
                                .buttonStyle(.link)
                                .font(.caption)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)

                    if isExpanded {
                        ForEach(runs.prefix(previewLimit)) { run in
                            runButton(run)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
                ClaudeThemeDivider()
            }
        }
        .sheet(isPresented: $showAll, onDismiss: {
            if let pendingRuntime {
                self.pendingRuntime = nil
                onOpenRuntime(pendingRuntime)
            }
        }) {
            NavigationStack {
                Group {
                    if runs.isEmpty {
                        ContentUnavailableView("No active runs", systemImage: "checkmark.circle")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(runs) { run in runButton(run, showsSelection: true) }
                            }
                            .padding(12)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle("Active now")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showAll = false }
                    }
                }
            }
            .frame(minWidth: 420, idealWidth: 480, minHeight: 420, idealHeight: 560)
        }
    }

    private func runButton(_ run: SidebarRun, showsSelection: Bool = false) -> some View {
        let isCurrent = showsSelection && (windowState.generalRoute?.hostsChat ?? true)
            && windowState.currentSessionId == run.id
        return SidebarRunButton(run: run, isCurrent: isCurrent) {
            showAll = false
            if let runtime = run.runtime {
                appState.markCompletionRead(for: run.id)
                if showsSelection { pendingRuntime = runtime }
                else { onOpenRuntime(runtime) }
            } else {
                appState.selectSession(id: run.id, inAgents: run.projectID == Project.globalChatID, in: windowState)
            }
        }
    }
}

private struct SidebarRunButton: View {
    let run: SidebarRun
    let isCurrent: Bool
    let open: () -> Void
    @State private var isHovered = false

    private var symbol: String {
        switch run.status {
        case .queued: "clock"
        case .running: "waveform"
        case .verifying: "checkmark.seal"
        case .needsApproval: "hand.raised.fill"
        case .completedUnread: "checkmark.circle.fill"
        }
    }

    var body: some View {
        let tint = switch run.status {
        case .queued: ClaudeTheme.textSecondary
        case .needsApproval: ClaudeTheme.statusWarning
        case .running, .verifying: ClaudeTheme.statusRunning
        case .completedUnread: ClaudeTheme.statusSuccess
        }
        Button(action: open) {
            HStack(spacing: 9) {
                Image(systemName: symbol)
                    .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 27, height: 27)
                    .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 2) {
                    Text(run.title)
                        .font(.system(size: ClaudeTheme.size(12), weight: .semibold))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                    HStack(spacing: 4) {
                        if run.isRemote { RemoteRuntimeIcon() }
                        Text(run.projectName)
                        Text("·")
                        Text(run.status.title)
                            .foregroundStyle(run.status == .needsApproval ? tint : ClaudeTheme.textSecondary)
                            .layoutPriority(1)
                    }
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                if run.status.queuePosition == nil, let progress = run.progress {
                    Text("\(progress.done)/\(progress.total)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .accessibilityLabel("\(progress.done) of \(progress.total) steps complete")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(isCurrent ? ClaudeTheme.accentSubtle : (isHovered ? ClaudeTheme.surfaceSecondary : .clear), in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .onHover { isHovered = $0 }
        .help("\(run.title) · \(run.projectName)")
        .accessibilityIdentifier("sidebar-run-\(run.id)")
    }
}
