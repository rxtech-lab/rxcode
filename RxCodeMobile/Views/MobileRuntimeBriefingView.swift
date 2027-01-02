import RuntimeProtocol
import RxCodeChatKit
import RxCodeSync
import SwiftUI

/// The runtime lists turns without their event logs. Use one row per conversation,
/// and load only the latest result for each of the first few project cards.
struct MobileRuntimeBriefingView: View {
    @EnvironmentObject private var state: MobileAppState
    let session: PairedRuntimeSession
    let onNewThread: (UUID) -> Void
    let onOpenRun: (UUID) -> Void

    var body: some View {
        if session.status?.allows(.conversations) == true {
            MobileBriefingView(onOpenSession: { id in
                if let run = UUID(uuidString: id), let conversation = session.projectConversation(for: run) {
                    onOpenRun(conversation.id)
                }
            }, onNewThread: onNewThread)
            .task(id: state.threadSummaries) {
                let latest = state.briefingGroups.sorted { $0.updatedAt > $1.updatedAt }
                for group in latest.prefix(3) {
                    guard !Task.isCancelled else { return }
                    await state.loadRuntimeBriefing(for: group)
                }
            }
        } else {
            ContentUnavailableView("Briefing Unavailable", systemImage: "lock",
                description: Text("This device needs permission to view conversations on \(session.machine.name)."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle("Briefing")
                .navigationSubtitle(session.machine.name)
        }
    }
}

extension RuntimeRun {
    /// A workspace's current branch may differ from the one used by an earlier turn.
    var briefingThread: MobileThreadSummary? {
        guard let workspace = submission.workspace else { return nil }
        let status: String = switch phase {
        case .accepted: String(localized: "Queued")
        case .running: String(localized: "Running")
        case .waiting: String(localized: "Awaiting approval")
        case .completed: String(localized: "Completed")
        case .failed: String(localized: "Failed")
        case .interrupted: String(localized: "Interrupted")
        }
        return MobileThreadSummary(
            sessionId: id.uuidString, projectId: workspace, branch: "",
            title: String(submission.prompt.prefix(240)), summary: "\(submission.provider.name) · \(status)",
            updatedAt: created, createdAt: created
        )
    }

    /// Providers stream text in chunks. Only the final contiguous response belongs
    /// in the briefing. Tool output, approvals and change logs stay in the thread.
    nonisolated var briefingResult: String {
        if let failure, !failure.isEmpty { return String(failure.prefix(6_000)) }
        guard let end = events.lastIndex(where: { $0.kind == .text }) else { return "" }
        let start = events[..<end].lastIndex(where: { $0.kind != .text }).map { $0 + 1 } ?? 0
        let text = events[start...end].lazy.map(\.text).joined()
        return String(text.prefix(6_000)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension MobileAppState {
    func applyRuntimeBriefingThreads(_ threads: [MobileThreadSummary]) {
        guard runtimeSession != nil, threads != threadSummaries else { return }
        // Keep cached responses only while the same turn is the latest for its day.
        let previous = Dictionary(uniqueKeysWithValues: briefingGroups.map { ($0.id, $0.threads.first?.id) })
        threadSummaries = threads
        guard !branchBriefings.isEmpty else { return }
        let unchanged = Set(briefingGroups.compactMap { group -> String? in
            guard let latest = group.threads.first, previous[group.id] == latest.id else { return nil }
            return group.id
        })
        branchBriefings.removeAll { !unchanged.contains($0.id) }
    }

    func loadRuntimeBriefing(for group: GroupedBriefing) async {
        guard let runtimeSession, runtimeSession.isOnline, runtimeSession.status?.allows(.conversations) == true,
              group.briefing == nil, let thread = group.threads.first, let id = UUID(uuidString: thread.id),
              runtimeSession.runs.first(where: { $0.id == id })?.phase.active == false,
              let run = try? await runtimeSession.request(.fetch(id, after: 0)).runs?.first,
              !Task.isCancelled, runtimeSession.status?.allows(.conversations) == true,
              run.id == id, !run.phase.active, run.submission.workspace == group.projectId,
              let current = briefingGroups.first(where: { $0.key == group.key }),
              current.threads.first?.id == thread.id, current.briefing == nil else { return }
        let result = run.briefingResult
        guard !result.isEmpty else { return }
        branchBriefings.append(MobileBranchBriefing(
            projectId: group.projectId, branch: group.branch, briefing: result,
            updatedAt: thread.updatedAt, day: group.day
        ))
    }

    func refreshBriefings() async {
        if let runtimeSession { await runtimeSession.refresh() }
        else {
            await refreshSnapshot()
            await loadBriefingHistory()
        }
    }
}
