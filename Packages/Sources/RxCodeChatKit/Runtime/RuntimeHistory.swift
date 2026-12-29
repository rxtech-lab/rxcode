import Foundation
import RuntimeProtocol
import RxCodeRuntimeCore

/// One snapshot belongs to one paired machine. No persisted transcript is used
/// to reconstruct authority after an access or host change.
struct RuntimeHistory {
    typealias Request = @MainActor (RuntimeCommand) async throws -> RuntimeReply

    private var cursor: RuntimeConversationCursor?
    private(set) var summaries: [RuntimeConversation] = []
    private(set) var runs: [RuntimeRun] = []

    func refreshed(paged: Bool, request: Request) async throws -> Self {
        var snapshot = self
        guard paged else {
            let runs = try await request(.runs).runs ?? []
            snapshot.cursor = nil
            snapshot.runs = runs
            snapshot.summaries = RuntimeConversation.group(runs)
            return snapshot
        }
        var threads = Dictionary(uniqueKeysWithValues: summaries.map { ($0.id, $0) })
        while true {
            try Task.checkCancellation()
            let reply = try await request(.conversations(after: snapshot.cursor, limit: 16))
            guard let page = reply.conversations, let next = reply.cursor,
                  reply.more != true || (snapshot.cursor != next && !page.isEmpty)
            else { throw RuntimeFailure("Missing conversation page") }
            if next.epoch != snapshot.cursor?.epoch { threads.removeAll() }
            for conversation in page { threads[conversation.id] = conversation }
            snapshot.cursor = next
            if reply.more != true { break }
        }
        snapshot.summaries = threads.values.sorted(by: RuntimeConversation.newestFirst)
        snapshot.runs = snapshot.summaries.reversed().map(\.latest)
        return snapshot
    }

    mutating func accepted(_ run: RuntimeRun) {
        // An acknowledgement can arrive again after a poll has already advanced
        // the turn. Preserve its host identity, phase and position in the list.
        guard !summaries.contains(where: { $0.runIDs.contains(run.id) }) else { return }
        if cursor == nil {
            runs.removeAll { $0.id == run.id }
            runs.append(run)
            summaries = RuntimeConversation.group(runs)
        } else {
            let thread = summaries.first { $0.id == run.conversationID || $0.latest.id == run.submission.parent }
            if let thread, thread.latest.id != run.submission.parent { return }
            let updated = thread?.updating(with: run) ?? RuntimeConversation(id: run.conversationID ?? run.id, turns: [run])
            summaries.removeAll { $0.id == updated.id }
            summaries.insert(updated, at: 0)
            runs = summaries.reversed().map(\.latest)
        }
    }

    /// A saved transcript is display-only. Resume from it only after a fresh
    /// directory response confirms the same conversation and chain of turns.
    func personalHistory(for agent: RuntimeAgent, cached: [RuntimeRun], paged: Bool,
                         request: Request) async throws -> [RuntimeRun] {
        guard let latest = MachineAgents.latest(agent, runs: runs),
              let thread = summaries.first(where: { $0.latest.id == latest.id }) else { return [] }
        let matches = cached.first?.conversationID == thread.id && thread.runIDs.starts(with: cached.map(\.id))
        // Legacy .fetch skips completed turns. Always get a fresh session for the head.
        let prefix = matches ? (paged ? cached : Array(cached.dropLast())) : []
        do {
            return try await Self.history(for: thread.id, updating: prefix, paged: paged, request: request)
        } catch let failure as RuntimeFailure where !prefix.isEmpty &&
            ["Invalid history cursor", "Invalid run identity", "Unexpected conversation change"].contains(failure.message) {
            // A restored host journal may be shorter than our last saved page.
            try Task.checkCancellation()
            return try await Self.history(for: thread.id, updating: [], paged: paged, request: request)
        }
    }

    static func history(for reference: UUID, updating: [RuntimeRun], paged: Bool,
                        request: Request) async throws -> [RuntimeRun] {
        if !paged {
            let runs = try await request(.runs).runs ?? []
            guard let thread = RuntimeConversation.group(runs).first(where: { $0.contains(reference) }) else {
                throw RuntimeFailure("Conversation unavailable")
            }
            let existing = Dictionary(uniqueKeysWithValues: updating.map { ($0.id, $0) })
            var result: [RuntimeRun] = []
            for id in thread.runIDs {
                try Task.checkCancellation()
                if let previous = existing[id], !previous.phase.active {
                    result.append(previous)
                    continue
                }
                let seen = existing[id]?.events.last?.id ?? 0
                guard var turn = try await request(.fetch(id, after: seen)).runs?.first, turn.id == id else {
                    throw RuntimeFailure("Missing turn")
                }
                turn.conversationID = thread.id
                turn.agentReadAt = existing[id]?.agentReadAt ?? turn.agentReadAt
                turn.events = (existing[id]?.events ?? []) + turn.events.filter { $0.id > seen }
                result.append(turn)
            }
            return result
        }
        // A queued follow-up is already in history while the previous run
        // can still emit a receipt, request approval, or finish its reply.
        var timeline = updating
        if let active = timeline.firstIndex(where: { $0.phase.active }) {
            timeline.removeSubrange((active + 1)...)
        }
        while true {
            try Task.checkCancellation()
            let head = timeline.last
            let event = head?.events.last?.id ?? 0
            let reply = try await request(.history(reference, after: head?.id, event: event, limit: 16))
            guard var page = reply.runs, !page.isEmpty else { throw RuntimeFailure("Missing history page") }
            if let head, page[0].id == head.id, let readAt = head.agentReadAt {
                page[0].agentReadAt = readAt
            }
            try ConversationState.append(page, to: &timeline)
            if reply.more != true { return timeline }
            guard timeline.last?.id != head?.id || (timeline.last?.events.last?.id ?? 0) > event else {
                throw RuntimeFailure("Invalid history cursor")
            }
        }
    }
}
