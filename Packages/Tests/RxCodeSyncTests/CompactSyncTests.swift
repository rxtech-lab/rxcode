import Foundation
import RxCodeCore
import Testing
@testable import RxCodeSync

struct CompactSyncTests {
    let project = UUID()
    let now = Date(timeIntervalSinceReferenceDate: 1234)

    func summary(_ id: String, text: String = "Summary") -> MobileThreadSummary {
        MobileThreadSummary(sessionId: id, projectId: project, branch: "main", title: id,
                            summary: text, updatedAt: now)
    }

    @Test func pagingOnlyPrunesSummariesForOptedInPhones() async throws {
        let sessions = ["open", "archived"].map {
            SessionSummary(id: $0, projectId: project, title: $0, updatedAt: now,
                           isPinned: false, isArchived: $0 == "archived")
        }
        let summaries = [summary("open"), summary("archived"), summary("orphan")]
        func page(_ revision: String?) -> SnapshotPayload {
            SnapshotPayload(projects: [], sessions: sessions, threadSummaries: summaries,
                            briefingRevision: revision).pagingThreads()
        }
        #expect(page(nil).threadSummaries == summaries)
        let compact = try await page("new").fitting()
        let encoded = try JSONEncoder().encode(try #require(compact))
        let decoded = try JSONDecoder().decode(SnapshotPayload.self, from: encoded)
        #expect(decoded.briefingRevision == "new")
        #expect(decoded.threadSummaries == [summary("open")])
        #expect(decoded.threadPages?.first?.archivedCount == 1)
        let legacy = try JSONDecoder().decode(SubscribeSessionPayload.self, from: Data(#"{"sessionID":"open"}"#.utf8))
        #expect(legacy.compactSync == nil)
    }

    @Test func briefingTransferReassemblesAndAppliesDeletions() async throws {
        let large = summary("large", text: String(repeating: "A", count: BriefingHistoryTransfer.chunkBytes))
        let branch = MobileBranchBriefing(projectId: project, branch: "main", briefing: "old", updatedAt: now)
        let first = BriefingHistory(revision: "1", threads: [large, summary("gone")], branches: [branch])
        let second = BriefingHistory(revision: "2", threads: [large], branches: [])
        let transfer = BriefingHistoryTransfer()
        var data = try await transfer.chunk(.init(baseline: nil, revision: "1"), history: first)
        #expect(data.count == BriefingHistoryTransfer.chunkBytes)
        let tail = try await transfer.chunk(.init(baseline: nil, revision: "1", offset: data.count), history: first)
        data.append(tail)
        let original = try await BriefingHistory.decode(data, over: nil)
        #expect(original == first)
        let delta = try await transfer.chunk(.init(baseline: "1", revision: "2"), history: second)
        #expect(delta.count < 1024)
        let result = try await BriefingHistory.decode(delta, over: original)
        #expect(result == second)
        await #expect(throws: CocoaError.self) { try await BriefingHistory.decode(delta, over: nil) }
        let replacement = try await transfer.chunk(.init(baseline: "expired", revision: "2"), history: second)
        #expect(replacement.count == BriefingHistoryTransfer.chunkBytes)
        await #expect(throws: CocoaError.self) {
            try await transfer.chunk(.init(baseline: "1", revision: "2", offset: -1), history: second)
        }
    }

    @Test func onlyChangedRepliesCrossTheWire() async throws {
        let old = ChatMessage(role: .assistant, content: String(repeating: "cached", count: 20_000),
                              isResponseComplete: true)
        let next = ChatMessage(role: .user, content: "next")
        let hints = await ThreadHistoryPage.fingerprints([old])
        let page = try JSONDecoder().decode([ChatMessage].self, from: JSONEncoder().encode([old, next]))
        let delta = await ThreadHistoryPage.transfer(page, cached: hints)
        #expect(delta.messages == [next])
        let snap = SnapshotPayload(projects: [], sessions: [], activeSessionID: "thread",
                                   activeSessionMessages: delta.messages, historyOnly: true, historyOrder: delta.order)
        let fitted = try await snap.fitting()
        let data = try JSONEncoder().encode(try #require(fitted))
        #expect(data.count < 4096)
        let decoded = try JSONDecoder().decode(SnapshotPayload.self, from: data)
        let order = try #require(decoded.historyOrder)
        #expect(ThreadHistoryPage.restore(delta.messages, order: order, cached: [old]) == page)
        #expect(ThreadHistoryPage.restore(delta.messages, order: order, cached: []) == nil)
        var edited = old
        edited.content = "corrected"
        let changed = await ThreadHistoryPage.transfer([edited], cached: hints)
        #expect(changed.messages == [edited])
        let legacy = await ThreadHistoryPage.transfer(page, cached: nil)
        #expect(legacy.messages == page)
        #expect(legacy.order == nil)
    }

    @Test func briefingPagesKeepWholeDaysWithoutResendingEarlierRows() async throws {
        let old = summary("old")
        let today = now.addingTimeInterval(5 * 86_400)
        let branch = MobileBranchBriefing(projectId: project, branch: "main",
                                          briefing: String(repeating: "today", count: 10000), updatedAt: today)
        let history = BriefingHistory(revision: "1", threads: [old], branches: [branch])
        let transfer = BriefingHistoryTransfer()
        let data = try await transfer.chunk(.init(baseline: nil, revision: "1", days: 1), history: history)
        let first = try await BriefingHistory.decode(data, over: nil)
        #expect(first.threads.isEmpty)
        #expect(first.branches == [branch])
        #expect(first.hasOlder)
        let extra = try await transfer.chunk(.init(baseline: "1", revision: "1", days: 8, baselineDays: 1), history: history)
        #expect(extra.count < 1024)
        let all = try await BriefingHistory.decode(extra, over: first)
        #expect(all.threads == [old])
        #expect(all.branches == [branch])
        #expect(!all.hasOlder)
        let full = try await transfer.chunk(.init(baseline: nil, revision: "1"), history: history)
        let legacy = try await BriefingHistory.decode(full, over: nil)
        #expect(legacy == history)
    }

    @Test func filterOnlyBackgroundMessageBodies() {
        let update = SessionUpdatePayload(sessionID: "active", kind: .messageUpdated)
        #expect(update.shouldDeliver(to: "active"))
        #expect(!update.shouldDeliver(to: "background"))
        #expect(!update.shouldDeliver(to: nil))
        #expect(SessionUpdatePayload(sessionID: "id", kind: .streamingFinished).shouldDeliver(to: nil))
        #expect(SessionUpdatePayload(sessionID: "id", kind: .messageAppended, previousSessionID: "draft").shouldDeliver(to: nil))
        #expect(SessionUpdatePayload(sessionID: "id", kind: .messageUpdated, fileEditsChanged: true).shouldDeliver(to: nil))
    }
}
