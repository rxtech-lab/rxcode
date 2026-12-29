import Foundation
import RuntimeProtocol

/// Rebuilt on launch. Only the journal is durable. Scope changes and restarts
/// replace the snapshot even when no new turns have arrived.
struct ConversationIndex {
    private let all = UUID()
    private let regular = UUID()
    private var revision: UInt64 = 0
    private var revisions = [UUID: UInt64]()
    private(set) var turns = [UUID: [UUID]]()

    mutating func record(_ id: UUID, turns: [UUID]) {
        self.turns[id] = turns
        touch(id)
    }

    mutating func update(_ id: UUID, run: UUID) {
        // An earlier turn can still receive events while its successor is queued.
        if turns[id]?.last != run, turns[id]?.contains(run) != true { turns[id, default: []].append(run) }
        touch(id)
    }

    private mutating func touch(_ id: UUID) {
        revision += 1
        revisions[id] = revision
    }

    func page(after cursor: RuntimeConversationCursor?, limit: Int, assignments: Bool,
              runs: [UUID: RuntimeRun]) throws -> RuntimeReply {
        guard limit > 0 else { throw RuntimeFailure("Invalid page size") }
        let epoch = assignments ? all : regular
        let since = cursor.flatMap { $0.epoch == epoch && $0.revision <= revision ? $0.revision : nil } ?? 0
        let changes = revisions.filter { id, version in
            guard version > since, let head = turns[id]?.last else { return false }
            return assignments || runs[head]?.submission.delegatedBy == nil
        }.sorted { $0.value < $1.value }
        var reply = RuntimeReply()
        let page = changes.prefix(min(limit, 16))
        reply.conversations = page.compactMap { id, _ in
            guard let ids = turns[id] else { return nil }
            return RuntimeConversation(id: id, turns: ids.compactMap { runs[$0] })
        }
        reply.more = changes.count > page.count
        reply.cursor = .init(epoch: epoch, revision: page.last?.value ?? revision)
        return reply
    }

    /// Return the suffix of the client's last run (including its current
    /// approval and phase), then following turns. Resume at the last event ID.
    func history(_ reference: UUID, after: UUID?, event: Int, limit: Int,
                 runs: [UUID: RuntimeRun]) throws -> RuntimeReply {
        let id = runs[reference]?.conversationID ?? reference
        guard let ids = turns[id], limit > 0, event >= 0 else { throw RuntimeFailure("Unknown conversation") }
        var offset = 0
        var afterEvent = event
        if let after {
            guard let index = ids.firstIndex(of: after), let last = runs[after], event <= last.events.count else {
                throw RuntimeFailure("Invalid history cursor")
            }
            offset = index
            if event == last.events.count, index + 1 < ids.count {
                // Include the terminal status even if it arrived without another event.
                // With a single-turn page, advancing requires skipping a fully read turn.
                if limit == 1 { offset += 1; afterEvent = 0 }
            }
        } else if event != 0 { throw RuntimeFailure("Invalid history cursor") }
        var result = [RuntimeRun]()
        var bytes = 0
        var more = false
        for key in ids.dropFirst(offset) {
            guard result.count < min(16, limit), bytes < 1_500_000 else { more = true; break }
            guard var run = runs[key] else { throw RuntimeFailure("Unknown run") }
            bytes += run.submission.prompt.utf8.count
            var events = [RuntimeRun.Event]()
            for item in run.events.dropFirst(afterEvent) {
                if bytes >= 1_750_000 && !events.isEmpty { more = true; break }
                events.append(item)
                bytes += item.text.utf8.count + 64
                bytes += (item.tool?.inputJSON?.utf8.count ?? 0) + (item.tool?.output?.utf8.count ?? 0)
            }
            run.events = events
            result.append(run)
            if more { break }
            afterEvent = 0
        }
        var reply = RuntimeReply()
        reply.runs = result
        reply.more = more
        return reply
    }
}
