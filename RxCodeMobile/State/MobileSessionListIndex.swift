import Foundation
import RxCodeCore
import RxCodeSync

/// Derived once when session summaries change, rather than for every visible row
/// on every streaming message or unrelated app-state publication.
struct MobileSessionListIndex {
    struct ProjectRows {
        var threadCount = 0
        var activeJobCount = 0
        var lastActivity: Date?
        var sessions: [SessionSummary] = []
        var roots: [SessionSummary] = []
        var children: [String: [SessionSummary]] = [:]
    }

    var projects: [UUID: ProjectRows] = [:]
    var streamingSessionIDs: Set<String> = []
    /// Plan side chats reopen from the plan's history menu. Including them in
    /// the project rows would incorrectly label them as numbered code reviews.
    var planSideChats: [String: [SessionSummary]] = [:]

    init(sessions: [SessionSummary] = []) {
        let plans = Set(sessions.lazy.filter { $0.threadLabel == ChatSession.codingPlanLabel }.map(\.id))
        for session in sessions {
            if !session.isArchived, session.threadLabel == ChatSession.sideChatLabel,
               let parent = session.parentThreadId, plans.contains(parent) {
                planSideChats[parent, default: []].append(session)
            } else if !session.isArchived {
                projects[session.projectId, default: ProjectRows()].threadCount += 1
                projects[session.projectId, default: ProjectRows()].sessions.append(session)
            }
            if session.isStreaming {
                streamingSessionIDs.insert(session.id)
                projects[session.projectId, default: ProjectRows()].activeJobCount += 1
            }
            let previous = projects[session.projectId]?.lastActivity ?? session.updatedAt
            projects[session.projectId, default: ProjectRows()].lastActivity = max(previous, session.updatedAt)
        }
        planSideChats = planSideChats.mapValues { $0.sorted { $0.updatedAt > $1.updatedAt } }
        for id in Array(projects.keys) {
            guard var rows = projects[id] else { continue }
            rows.sessions.sort {
                if $0.isPinned != $1.isPinned { return $0.isPinned }
                if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
                return $0.id < $1.id
            }
            let ids = Set(rows.sessions.map(\.id))
            for session in rows.sessions {
                if let parent = session.parentThreadId, parent != session.id, ids.contains(parent) {
                    rows.children[parent, default: []].append(session)
                } else {
                    rows.roots.append(session)
                }
            }
            rows.children = rows.children.mapValues {
                $0.sorted {
                    if $0.updatedAt != $1.updatedAt { return $0.updatedAt < $1.updatedAt }
                    return $0.id < $1.id
                }
            }
            projects[id] = rows
        }
    }
}
