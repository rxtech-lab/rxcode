import RuntimeProtocol
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

extension MobileChatView {
    var source: any MobileChatSource {
        if let runtimeChat { return runtimeChat }
        if let runtimeAgent { return runtimeAgent }
        return MobileMacChatSource(state: state, sessionID: sessionID)
    }

    var messages: [ChatMessage] {
        source.messages
    }

    var currentProjectID: UUID? {
        runtimeChat?.workspaceID ?? state.sessionSummary(sessionID: sessionID)?.projectId
    }

    var browserLaunchURL: URL? {
        let threadURL = MobileBrowserURLDetector.detect(in: messages.map(\.content))
        if let threadURL { return threadURL }
        guard let projectID = currentProjectID else { return nil }
        let taskText = state.runTasks(for: projectID).flatMap { task in
            [task.commandPreview, task.terminalOutputTail ?? ""]
        }
        return MobileBrowserURLDetector.detect(in: taskText)
    }

    var title: String {
        state.sessionSummary(sessionID: resolvedSessionID)?.title ??
            (runtimeChat?.conversationID == nil && (runtimeChat != nil || MobileDraftSessionID.isDraft(sessionID))
                ? String(localized: "New Thread") : String(localized: "Thread"))
    }

    /// Live todos from synced messages when available, otherwise from the
    /// desktop session summary. Codex plan updates arrive as desktop-owned
    /// snapshots rather than `TodoWrite` message tool calls.
    var todos: [TodoItem]? {
        TodoExtractor.latest(in: messages)
            ?? state.sessionSummary(sessionID: sessionID)?.todos
    }

    /// The desktop-generated summary for this thread, if one exists. Summaries
    /// are produced once a thread finishes a turn, so live threads may not have
    /// one yet.
    var threadSummary: MobileThreadSummary? {
        state.threadSummary(sessionID: runtimeChat?.latest?.id.uuidString ?? sessionID)
    }

    var resolvedSessionID: String {
        runtimeChat?.conversationID?.uuidString ?? state.resolveSessionID(sessionID)
    }

    var isStreaming: Bool {
        source.isStreaming
    }

    var isThinking: Bool {
        state.isSessionThinking(sessionID)
    }

    var isLoadingMore: Bool {
        source.isLoadingMore
    }

    var isThreadLoadingMessages: Bool {
        source.isLoading
    }

    var shouldShowThreadLoading: Bool {
        if runtimeAgent != nil { return false }
        if let runtimeChat { return runtimeChat.isLoading && messages.isEmpty }
        return !MobileDraftSessionID.isDraft(sessionID)
            && messages.isEmpty
            && isThreadLoadingOverlayVisible
    }

    var queuedMessages: [QueuedUserMessage] {
        source.queue
    }

    /// `AskUserQuestion` calls awaiting an answer for this thread.
    var sessionQuestions: [PendingQuestionPayload] {
        usesRuntime ? [] : state.pendingQuestions(sessionID: sessionID)
    }

    /// Desktop prompts for this thread that open as a native alert.
    var sessionConfirmations: [PendingConfirmationPayload] {
        usesRuntime ? [] : state.pendingConfirmations(sessionID: sessionID).filter { $0.permission == nil }
    }

    /// Tool permission requests for this thread, shown as cards in the message list.
    var sessionPermissions: [PendingConfirmationPayload] {
        source.permissions
    }

    /// Every plan card for this thread (pending + decided), derived from the
    /// synced messages via the shared `PlanLogic`.
    var sessionPlans: [PendingPlan] {
        usesRuntime ? [] : state.pendingPlans(sessionID: sessionID)
    }

    /// Plans still awaiting a decision — what the plan banner surfaces.
    var pendingPlans: [PendingPlan] {
        sessionPlans.filter { !$0.isDecided && !$0.isStreaming }
    }

    /// Files edited across this thread, from the latest change overview the
    /// desktop sent — only when that overview belongs to this thread.
    var diffBannerEdits: [SyncFileEdit] {
        guard let changes = state.threadChanges,
              changes.sessionID == resolvedSessionID || changes.sessionID == sessionID
        else { return [] }
        return changes.turnEdits
    }

    /// The diff banner stays hidden mid-turn so it doesn't flicker as edits
    /// land; it reappears once the turn finishes and the overview refreshes.
    var shouldShowDiffBanner: Bool {
        !isStreaming && !diffBannerEdits.isEmpty
    }

    func refreshDiffBanner() async {
        guard !usesRuntime, !MobileDraftSessionID.isDraft(resolvedSessionID) else { return }
        await state.requestThreadChanges(sessionID: resolvedSessionID)
    }
}
