import Foundation
import RuntimeProtocol
import Testing
@testable import RuntimeHost

@Test func resourceRevisionsRejectStaleUpdatesAndRemoval() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let mac = RuntimeIdentity()
    _ = try await fixture.runtime.bootstrap(mac.id, setup: UUID())
    let status = try #require(try await fixture.send(.status, from: mac).status)
    #expect(status.allows(.resourceRevisions))
    var legacy = status
    legacy.capabilities = nil
    #expect(!legacy.supports(.resourceRevisions))

    let first = RuntimeResource(name: "review", kind: .skill, provider: .codex, content: "Review changes")
    let create = RuntimeCommand.editResource(first.id, replacement: first, revision: nil)
    #expect(try await fixture.send(create, from: mac).resources == [first])
    #expect(try await fixture.send(create, from: mac).error != nil)
    var next = first
    next.content = "Review tests"
    let revision = try first.revision()
    let update = RuntimeCommand.editResource(first.id, replacement: next, revision: revision)
    #expect(try await fixture.send(update, from: mac).resources == [next])
    #expect(try await fixture.send(update, from: mac).error != nil)
    #expect(try await fixture.send(.editResource(first.id, replacement: nil, revision: revision), from: mac).error != nil)
    #expect(try await fixture.send(.resources, from: mac).resources == [next])
    let remove = RuntimeCommand.editResource(first.id, replacement: nil, revision: try next.revision())
    _ = try await fixture.runtime.execute(.grant(mac.id, RuntimePermission.invited))
    #expect(try await fixture.send(remove, from: mac).error != nil)
    #expect(try await fixture.runtime.execute(.resources).resources == [next])
    _ = try await fixture.runtime.execute(remove)
    #expect(try await fixture.runtime.execute(.resources).resources == [])
}
