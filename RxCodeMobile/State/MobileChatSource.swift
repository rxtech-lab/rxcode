import Foundation
import RxCodeChatKit
import RxCodeCore
import RxCodeSync

enum MobileAgentNotice {
    case connection(String, (() -> Void)?)
    case reconnecting, missingProvider(String), retry(() -> Void), awaitingApproval
}

/// The transcript observes either the Mac mirror or a single runtime's journal.
/// Both expose the same chat actions. Only the Mac adapter touches sync transport.
@MainActor
protocol MobileChatSource {
    var peer: String { get }
    var messages: [ChatMessage] { get }
    var canDeleteSentMessages: Bool { get }
    var runtimePromptDeletions: RuntimePromptDeletions? { get }
    var isStreaming: Bool { get }
    var isLoading: Bool { get }
    var isLoadingMore: Bool { get }
    var hasMore: Bool { get }
    var queue: [QueuedUserMessage] { get }
    var permissions: [PendingConfirmationPayload] { get }
    func subscribe(agent: Bool) async
    func loadMore() async
    func send(_ text: String, projects: [UUID], cloudProjects: [String], resume: Bool) async -> Bool
    func stop() async
    func removeQueued(_ id: UUID) async
    func editQueued(_ id: UUID, text: String?, interrupt: Bool) async throws
    func decide(_ id: String, decision: MobilePermissionDecision) async throws
}

extension MobileChatSource {
    /// Keep the complete history for paging, provider updates and delivery tracking.
    func displayedMessages(agentConversation: Bool) -> [ChatMessage] {
        let history = messages
        if let runtimePromptDeletions {
            let deleted = runtimePromptDeletions.ids
            guard !deleted.isEmpty else { return history }
            return history.filter { $0.role != .user || !deleted.contains($0.id) }
        }
        // Agent layout applies individual bubble deletions after folding reactions.
        guard !agentConversation, history.contains(where: { $0.hidesAgentBubble() }) else { return history }
        return history.filter { !$0.hidesAgentBubble() }
    }
}

struct MobileMacChatSource: MobileChatSource {
    let state: MobileAppState
    let sessionID: String

    var peer: String { state.pairedDesktopPubkey }
    var messages: [ChatMessage] { state.messages(sessionID: sessionID) }
    var canDeleteSentMessages: Bool { state.isPaired && !MobileDraftSessionID.isDraft(state.resolveSessionID(sessionID)) }
    var runtimePromptDeletions: RuntimePromptDeletions? { nil }
    var isStreaming: Bool { state.isSessionStreaming(sessionID) }
    var isLoading: Bool { state.isLoadingThreadMessages(sessionID: sessionID) }
    var isLoadingMore: Bool { state.isLoadingMoreMessages(sessionID: sessionID) }
    var hasMore: Bool { state.hasMoreMessages(sessionID: sessionID) }
    var queue: [QueuedUserMessage] { state.queuedMessages(sessionID: sessionID) }
    var permissions: [PendingConfirmationPayload] {
        state.pendingConfirmations(sessionID: sessionID).filter { $0.permission != nil }
    }

    func subscribe(agent: Bool) async {
        await state.subscribe(to: state.resolveSessionID(sessionID), automaticallyLoadHistory: agent)
    }

    func loadMore() async { _ = await state.loadMoreMessages(sessionID: sessionID) }

    func send(_ text: String, projects: [UUID], cloudProjects: [String], resume: Bool) async -> Bool {
        await state.sendUserMessage(text, sessionID: sessionID, resumeInterruptedTurn: resume ? true : nil,
                                    referencedProjectIDs: projects, referencedCloudProjectIDs: cloudProjects)
    }

    func stop() async { await state.cancelStream(sessionID: sessionID) }
    func removeQueued(_ id: UUID) async { await state.removeQueuedMessage(sessionID: sessionID, queuedID: id) }

    func editQueued(_ id: UUID, text: String?, interrupt: Bool) async throws {
        try await state.queueMessageAction(sessionID: sessionID, queuedID: id, text: text, interrupt: interrupt)
    }

    func decide(_ id: String, decision: MobilePermissionDecision) async throws {
        try await state.respondToConfirmation(id: id, confirmed: decision != .deny, always: decision == .allowAlways)
    }
}
