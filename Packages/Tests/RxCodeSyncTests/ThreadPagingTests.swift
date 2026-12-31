import Foundation
import RxCodeCore
import Testing
@testable import RxCodeSync

@Suite("Thread paging")
struct ThreadPagingTests {
    private let project = Project(name: "Project", path: "/tmp/project")

    private func thread(_ id: Int, archived: Bool = false, pinned: Bool = false, streaming: Bool = false,
                        parent: String? = nil, label: String? = nil, at time: Int? = nil) -> SessionSummary {
        SessionSummary(id: name(id), projectId: project.id, title: "Thread \(id)",
                       updatedAt: Date(timeIntervalSince1970: Double(time ?? id) + 0.123_456),
                       isPinned: pinned, isArchived: archived, isStreaming: streaming,
                       parentThreadId: parent, threadLabel: label)
    }

    private func name(_ id: Int) -> String { String(format: "t%04d", id) }

    private func snapshot(_ threads: [SessionSummary], active: String? = nil) -> SnapshotPayload {
        SnapshotPayload(projects: [project], sessions: threads.sortedForThreadList(), activeSessionID: active)
    }

    private func page(_ threads: [SessionSummary], after: ThreadPageCursor?, archived: Bool = false, limit: Int = 10) -> ThreadPageResult {
        let page = ThreadPaging.page(of: threads, for: .init(projectId: project.id, archived: archived, after: after, limit: limit))
        return ThreadPageResult(sessions: page.items, cursor: page.cursor, remainingCount: page.remainingCount)
    }

    /// The phone's side: a snapshot followed by `count` loaded pages.
    private func phone(_ threads: [SessionSummary], pages count: Int) throws -> (LoadedThreadPages, [SessionSummary]) {
        var loaded = LoadedThreadPages()
        let first = snapshot(threads).pagingThreads(pageSize: 10)
        let info = try #require(first.threadPages?.first)
        var sessions = loaded.merge(sessions: first.sessions, pages: [info], known: [])
        for _ in 0..<count {
            let next = loaded.begin(info)
            let start = try #require(next)
            sessions = loaded.apply(page(threads, after: start), after: start, project: project.id, to: sessions)
        }
        return (loaded, sessions)
    }

    private func merge(_ threads: [SessionSummary], into loaded: inout LoadedThreadPages, known: [SessionSummary]) -> [SessionSummary] {
        let next = snapshot(threads).pagingThreads(pageSize: 10)
        return loaded.merge(sessions: next.sessions, pages: next.threadPages ?? [], known: known)
    }

    @Test("A paged snapshot keeps the newest threads and everything that needs attention")
    func snapshotContents() throws {
        var threads = (0..<40).map { thread($0) }
        threads[0] = thread(0, pinned: true)
        threads[1] = thread(1, streaming: true)
        threads[2] = thread(2, parent: name(39), label: "Code Review")
        threads += (100..<150).map { thread($0, archived: true) }
        let paged = snapshot(threads, active: name(100)).pagingThreads(opened: [name(101)], pageSize: 10)
        let expected = Set((30..<40).map(name) + [0, 1, 2, 100, 101].map(name))
        #expect(Set(paged.sessions.map(\.id)) == expected)
        let info = try #require(paged.threadPages?.first)
        #expect(info.threadCount == 40)
        #expect(info.archivedCount == 50)
        #expect(info.olderCount == 29)
        #expect(info.cursor?.id == name(30))
        #expect(info.lastActivity == threads.last?.updatedAt)
    }

    @Test("Pages survive encoding and cover every thread exactly once, including equal dates")
    func pagesCoverHistory() throws {
        let threads = (0..<95).map { thread($0, archived: true, at: $0 / 7) }
        var cursor: ThreadPageCursor?
        var seen: [String] = []
        repeat {
            let result = try JSONDecoder().decode(ThreadPageResult.self, from: JSONEncoder().encode(page(threads, after: cursor, archived: true)))
            seen += result.sessions.map(\.id)
            cursor = result.cursor
            if result.remainingCount == 0 { break }
        } while seen.count < 200
        #expect(seen.count == 95)
        #expect(Set(seen).count == 95)
    }

    @Test("Loaded pages survive new snapshots, also when new threads push others out")
    func retainsLoadedPages() throws {
        var threads = (0..<50).map { thread($0) }
        var (loaded, sessions) = try phone(threads, pages: 2)
        #expect(sessions.count == 30)
        threads += (50..<53).map { thread($0) }
        sessions = merge(threads, into: &loaded, known: sessions)
        #expect(sessions.map(\.id) == (20..<53).reversed().map(name))
        #expect(loaded.stale.isEmpty)
        // An older loaded thread becomes active.
        threads[25] = thread(25, at: 60)
        sessions = merge(threads, into: &loaded, known: sessions)
        #expect(sessions.count == 33)
        #expect(sessions.first?.id == name(25))
        #expect(loaded.stale.isEmpty)
    }

    @Test("A thread pushed out during the first request is not lost")
    func firstRequestRace() throws {
        var threads = (0..<30).map { thread($0) }
        let first = snapshot(threads).pagingThreads(pageSize: 10)
        let info = try #require(first.threadPages?.first)
        var loaded = LoadedThreadPages()
        var sessions = loaded.merge(sessions: first.sessions, pages: [info], known: [])
        let next = loaded.begin(info)
        let start = try #require(next)
        threads += [thread(30), thread(31)]
        sessions = merge(threads, into: &loaded, known: sessions)
        sessions = loaded.apply(page(threads, after: start), after: start, project: project.id, to: sessions)
        #expect(sessions.map(\.id) == (10..<32).reversed().map(name))
    }

    @Test("A thread removed on the Mac is dropped once its range is loaded again")
    func refreshesStaleRange() throws {
        var threads = (0..<50).map { thread($0) }
        var (loaded, sessions) = try phone(threads, pages: 2)
        threads.remove(at: 25)
        threads[22] = thread(22, archived: true)
        sessions = merge(threads, into: &loaded, known: sessions)
        #expect(loaded.stale == [project.id])
        #expect(sessions.count == 30)
        let start = try #require(snapshot(threads).pagingThreads(pageSize: 10).threadPages?.first?.cursor)
        sessions = loaded.apply(page(threads, after: start, limit: 20), after: start, project: project.id, to: sessions)
        #expect(!sessions.contains { $0.id == name(25) || $0.id == name(22) })
        sessions = merge(threads, into: &loaded, known: sessions)
        #expect(loaded.stale.isEmpty)
        #expect(sessions.count == 30)
    }

    @Test("Everything is dropped with its project, and an older Mac's full list is used as sent")
    func removedProjectAndOlderMac() throws {
        let threads = (0..<50).map { thread($0) }
        let (loaded, sessions) = try phone(threads, pages: 1)
        var removed = loaded
        #expect(removed.merge(sessions: [], pages: [], known: sessions).isEmpty)
        #expect(removed.positions.isEmpty)

        let old = SnapshotPayload(projects: [project], sessions: threads)
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        #expect(object["threadPages"] == nil)
        object["unknown"] = 1
        let decoded = try JSONDecoder().decode(SnapshotPayload.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.threadPages == nil)
        #expect(try JSONDecoder().decode(RequestSnapshotPayload.self, from: Data("{}".utf8)).pagesThreads == nil)
    }

    @Test("Limiting the size of a paged snapshot keeps its page information")
    func fittingKeepsPages() async throws {
        let paged = snapshot((0..<50).map { thread($0) }).pagingThreads(pageSize: 10)
        let fitted = try #require(try await paged.fitting())
        #expect(fitted.threadPages == paged.threadPages)
        #expect(fitted.sessions == paged.sessions)
    }
}
