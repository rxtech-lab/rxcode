import Foundation
import RuntimeProtocol
import Testing
@testable import RuntimeHost

@Test func appCatalogIsScopedToTheActiveProfileAndRequiresConversationAccess() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let phone = RuntimeIdentity()
    _ = try await fixture.runtime.bootstrap(phone.id, setup: UUID())
    _ = try await fixture.runtime.execute(.grant(phone.id, RuntimePermission.invited))
    let status = try #require(try await fixture.send(.status, from: phone).status)
    #expect(status.allows(.agentApps))
    let agents = ["Scout", "Reviewer"].map {
        RuntimeAgent(id: UUID(), name: $0, instructions: "", provider: .codex, model: nil)
    }
    for agent in agents {
        _ = try await fixture.runtime.execute(.saveAgent(agent))
        let command = RuntimeCommand.agentApps(agent.id)
        let absent = try await fixture.send(command, from: phone)
        #expect(absent.data == nil && absent.error == nil)
        let folder = fixture.root.appendingPathComponent("agents/\(agent.id)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let empty = try await fixture.send(command, from: phone)
        #expect(empty.data == nil && empty.error == nil)
        try Data("[{\"title\":\"\(agent.name)\"}]".utf8).write(to: folder.appendingPathComponent("rxcode-apps.json"))
    }
    for agent in agents {
        let catalog = try await fixture.send(.agentApps(agent.id), from: phone)
        #expect(catalog.data == Data("[{\"title\":\"\(agent.name)\"}]".utf8))
    }
    _ = try await fixture.runtime.execute(.removeAgent(agents[0].id))
    #expect(try await fixture.send(.agentApps(agents[0].id), from: phone).error != nil)
    for permission in [RuntimePermission.projects, .execute] {
        _ = try await fixture.runtime.execute(.grant(phone.id, [.status, permission]))
        #expect(try await fixture.send(.status, from: phone).status?.allows(.agentApps) == false)
        let denied = try await fixture.send(.agentApps(agents[1].id), from: phone)
        #expect(denied.error != nil && denied.data == nil)
    }
}

@Test func appCatalogRejectsOversizedFilesAndLinks() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let files = FileManager.default
    let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .codex, model: nil)
    _ = try await fixture.runtime.execute(.saveAgent(agent))
    let command = RuntimeCommand.agentApps(agent.id)
    let folder = fixture.root.appendingPathComponent("agents/\(agent.id)")
    let catalog = folder.appendingPathComponent("rxcode-apps.json")
    try files.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data(count: RuntimeFileMetadata.editorLimit + 1).write(to: catalog)
    await #expect(throws: RuntimeFailure.self) { _ = try await fixture.runtime.execute(command) }
    try files.removeItem(at: catalog)
    let other = fixture.root.appendingPathComponent("rxcode-apps.json")
    try Data("[]".utf8).write(to: other)
    try files.createSymbolicLink(at: catalog, withDestinationURL: other)
    await #expect(throws: RuntimeFailure.self) { _ = try await fixture.runtime.execute(command) }
    try files.removeItem(at: catalog)
    try files.linkItem(at: other, to: catalog)
    await #expect(throws: RuntimeFailure.self) { _ = try await fixture.runtime.execute(command) }
    try files.removeItem(at: folder)
    try files.createSymbolicLink(at: folder, withDestinationURL: fixture.root)
    await #expect(throws: RuntimeFailure.self) { _ = try await fixture.runtime.execute(command) }
}
