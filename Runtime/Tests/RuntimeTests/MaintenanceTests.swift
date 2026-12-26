import Foundation
import RuntimeProtocol
import Testing

@testable import RuntimeHost

@Test func maintenanceWindow() throws {
    var policy = RuntimeSchedule()
    let sunday = try #require(ISO8601DateFormatter().date(from: "2026-12-26T19:00:00Z"))
    policy.timeZone = "Asia/Hong_Kong"
    #expect(!policy.eligible(at: sunday))
    policy.mode = .scheduled
    #expect(policy.eligible(at: sunday))
    #expect(!policy.eligible(at: sunday.addingTimeInterval(-1)))
    #expect(!policy.eligible(at: sunday.addingTimeInterval(7200)))
    policy.mode = .automatic
    #expect(policy.eligible(at: sunday.addingTimeInterval(-1)))
    policy.timeZone = "Unknown"
    #expect(!policy.valid)
}

@Test func pauseAndPreviewAccess() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let a = RuntimeIdentity()
    let b = RuntimeIdentity()
    _ = try await f.runtime.bootstrap(a.id, setup: UUID())
    _ = try await f.runtime.bootstrap(b.id, setup: UUID())
    _ = try await f.runtime.execute(.grant(b.id, [.status]))
    try await f.runtime.share(3000, enabled: true)
    #expect(try await f.send(.preview(.list), from: a).ports == [3000])
    #expect(try await f.send(.preview(.list), from: b).error != nil)
    #expect(try await f.send(.preview(.open(UUID(), 3001)), from: a).error != nil)
    #expect(try await f.send(.update, from: b).error != nil)
    try await f.runtime.pause(scheduled: false)
    #expect(try await f.send(.preview(.open(UUID(), 3000)), from: a).error != nil)
    await f.runtime.resume()
    let stream = UUID()
    #expect(try await f.send(.preview(.open(stream, 3000)), from: a).error == nil)
    await #expect(throws: RuntimeFailure.self) { try await f.runtime.pause(scheduled: false) }
    _ = try await f.runtime.execute(.revoke(a.id))
    try await f.runtime.pause(scheduled: false)
    #expect(try await f.send(.preview(.exchange(stream, 0, Data())), from: a).error != nil)
}
