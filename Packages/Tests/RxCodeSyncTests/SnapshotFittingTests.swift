import Foundation
import RxCodeCore
import Testing
@testable import RxCodeSync

@Suite("Snapshot relay limit")
struct SnapshotFittingTests {
    private let project = Project(name: "Project", path: "/tmp/project")

    private func session(_ id: String, age: Int, archived: Bool, pinned: Bool = false) -> SessionSummary {
        SessionSummary(id: id, projectId: project.id, title: "Thread \(id)", updatedAt: Date(timeIntervalSince1970: Double(1_000_000 - age)),
                       isPinned: pinned, isArchived: archived)
    }

    private func summary(_ id: String, age: Int, length: Int = 400) -> MobileThreadSummary {
        MobileThreadSummary(sessionId: id, projectId: project.id, branch: "main", title: id,
                            summary: String(repeating: "summary/", count: length / 8), updatedAt: Date(timeIntervalSince1970: Double(1_000_000 - age)))
    }

    private func size(_ payload: SnapshotPayload) throws -> Int { try JSONEncoder().encode(payload).count }

    @Test("A snapshot within the limit keeps every session and summary in order")
    func smallSnapshotIsUnchanged() async throws {
        let payload = SnapshotPayload(
            projects: [project],
            sessions: [session("old", age: 9, archived: true), session("live", age: 1, archived: false)],
            threadSummaries: [summary("old", age: 9), summary("live", age: 1), summary("deleted", age: 5)],
            activeSessionID: "live", seq: 42
        )
        let fitted = try #require(try await payload.fitting())
        #expect(fitted.sessions == payload.sessions)
        #expect(fitted.threadSummaries == payload.threadSummaries)
        #expect(fitted.seq == 42)
        #expect(fitted.activeSessionID == "live")
    }

    @Test("An oversized snapshot drops the oldest archived sessions with their summaries")
    func oversizedSnapshotKeepsActiveAndRecentHistory() async throws {
        let live = [session("live", age: 5_000, archived: false), session("pinned", age: 6_000, archived: true, pinned: true)]
        let archived = (0..<400).map { session("a\($0)", age: $0, archived: true) }
        let payload = SnapshotPayload(
            projects: [project], sessions: archived + live,
            threadSummaries: (0..<400).map { summary("a\($0)", age: $0) } + [summary("live", age: 5_000)]
        )
        let limit = 100_000
        #expect(try size(payload) > limit)
        let (fitted, budgetBytes) = try #require(try await payload.fittingWithSize(maximumBytes: limit))
        let fittedSize = try size(fitted)
        #expect((fittedSize...fittedSize + 2).contains(budgetBytes))
        #expect(fittedSize <= limit)
        #expect(fittedSize > limit - 2_000)
        let kept = fitted.sessions.filter { $0.isArchived && !$0.isPinned }.map(\.id)
        #expect(!kept.isEmpty)
        #expect(kept == (0..<kept.count).map { "a\($0)" })
        #expect(fitted.sessions.suffix(2).map(\.id) == ["live", "pinned"])
        #expect(Set(fitted.threadSummaries?.map(\.sessionId) ?? []) == Set(kept + ["live"]))
    }

    @Test("A snapshot whose required content is too large is not sent")
    func requiredContentOverLimit() async throws {
        let payload = SnapshotPayload(projects: [project], sessions: (0..<50).map { session("s\($0)", age: $0, archived: false) })
        #expect(try await payload.fitting(maximumBytes: 1_000) == nil)
    }

    @Test("The default limit leaves room for relay encryption and encoding")
    func defaultLimitFitsRelayEnvelope() throws {
        // Ciphertext is effectively random. JSONEncoder also escapes each "/" in its Base64.
        let ciphertext = Data((0..<SnapshotPayload.maximumEncodedBytes).map { UInt8(truncatingIfNeeded: $0 &* 2_654_435_761 >> 13) })
        let envelope = try JSONEncoder().encode(["ct": ciphertext.base64EncodedString()])
        #expect(envelope.count < 10 * 1024 * 1024 - 4_096)
    }
}
