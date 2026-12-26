import Foundation
import RxCodeCore

extension AppState {
    /// Sessions currently streaming, anywhere across all windows.
    /// Reads `sessionActivity` (not `sessionStates`) so the menu bar label doesn't
    /// re-render its image on every stream event.
    var inProgressSessionCount: Int {
        sessionActivity.values.count { activity in
            activity.isStreaming && activity.activeStreamId.flatMap(core.threadScheduler.position) == nil
        }
    }

    /// Sessions whose stream finished but the user hasn't selected since. Cleared
    /// on session select via `hasUncheckedCompletion`.
    var uncheckedFinishedSessionCount: Int {
        sessionActivity.values.reduce(0) { $0 + ($1.hasUncheckedCompletion ? 1 : 0) }
    }

    /// Unread assistant message count for a single local agent's conversation.
    func unreadAgentMessageCount(for agentID: UUID) -> Int {
        max(0, unreadAgentMessageCounts[agentID, default: 0])
    }

    /// Total unread assistant messages across all active local agents.
    var totalUnreadAgentMessageCount: Int {
        agentProfiles.reduce(0) { $0 + unreadAgentMessageCount(for: $1.id) }
    }

    /// Clears unread message counts for `agentID` and clears any unchecked completion
    /// marker on its primary conversation thread.
    func markAgentMessagesRead(for agentID: UUID) {
        if unreadAgentMessageCounts[agentID] != nil {
            unreadAgentMessageCounts.removeValue(forKey: agentID)
        }
        if let agent = agentProfile(id: agentID), let summary = agentConversationSummary(agent) {
            markCompletionRead(for: summary.id)
        }
    }
}
