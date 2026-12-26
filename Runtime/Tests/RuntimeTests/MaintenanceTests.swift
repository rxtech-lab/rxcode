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

@Test func providerInstallationOutlivesItsRequest() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let key = RuntimeIdentity()
    _ = try await f.runtime.bootstrap(key.id, setup: UUID())
    let npm = f.root.appendingPathComponent("npm")
    func script(_ body: String) throws {
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: npm)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: npm.path)
    }
    func result(_ id: UUID) async throws -> RuntimeInstallation {
        for _ in 0..<200 {
            if let item = try await f.send(.status, from: key).status?.installation, item.id == id, item.finished {
                return item
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw RuntimeFailure("Installation did not finish")
    }
    let gate = f.root.appendingPathComponent("gate").path
    try script("while [ ! -e '\(gate)' ]; do sleep 0.05; done")
    let first = try #require(try await f.send(.install(.codex), from: key).installation)
    #expect(!first.finished)
    #expect(try await f.send(.status, from: key).status?.installation == first)
    #expect(try await f.send(.install(.claude), from: key).error == "Another installation is active")
    await #expect(throws: RuntimeFailure.self) { try await f.runtime.pause(scheduled: false) }
    try Data().write(to: URL(fileURLWithPath: gate))
    #expect(try await result(first.id).error == nil)

    try script("exit 1")
    let second = try #require(try await f.send(.install(.claude), from: key).installation)
    #expect(try await result(second.id).error != nil)

    // A child outlives npm unless the whole group is stopped.
    try script("sleep 30; true")
    let third = try await f.runtime.installProvider(.opencode, limit: 0.2)
    #expect(try await result(third.id).error != nil)
}
