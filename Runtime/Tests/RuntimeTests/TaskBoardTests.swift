import Foundation
import RuntimeProtocol
import Testing

@testable import RuntimeHost

@Test func taskBoardPersistsOutsideTheWorkingCopyAndRejectsStaleEdits() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let runtime = fixture.runtime
    let project = UUID()
    let other = UUID()
    let board = Data(#"{"tasks":[]}"#.utf8)
    let create = RuntimeCommand.saveTaskBoard(project, data: board, revision: nil)
    await #expect(throws: RuntimeFailure.self) { try await runtime.execute(create) }
    await #expect(throws: RuntimeFailure.self) { try await runtime.execute(.taskBoard(project)) }
    for id in [project, other] {
        try FileManager.default.createDirectory(
            at: fixture.root.appendingPathComponent("workspaces/" + id.uuidString), withIntermediateDirectories: true)
        _ = try await runtime.execute(.link(id: id, folder: id.uuidString))
    }
    let empty = try await runtime.execute(.taskBoard(project))
    #expect(empty.data == nil && empty.revision == nil)
    let first = try #require(try await runtime.execute(create).revision)
    #expect(try await runtime.execute(.taskBoard(other)).data == nil)
    #expect(try await runtime.execute(.list(project, path: "")).files == [])
    await #expect(throws: RuntimeFailure.self) { try await runtime.execute(create) }
    let update = Data(#"{"tasks":[],"stories":[]}"#.utf8)
    let save = RuntimeCommand.saveTaskBoard(project, data: update, revision: first)
    let second = try #require(try await runtime.execute(save).revision)
    #expect(second != first)
    await #expect(throws: RuntimeFailure.self) { try await runtime.execute(save) }
    for invalid in [Data("invalid".utf8), Data("[]".utf8), board + Data(repeating: 32, count: 2_000_000)] {
        await #expect(throws: RuntimeFailure.self) {
            try await runtime.execute(.saveTaskBoard(project, data: invalid, revision: second))
        }
    }
    let restored = try Runtime(root: fixture.root)
    let saved = try await restored.execute(.taskBoard(project))
    #expect(saved.revision == second && saved.data == update)
}

@Test func taskBoardAccessFollowsProjectPermissions() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let phone = RuntimeIdentity()
    _ = try await fixture.runtime.bootstrap(phone.id, setup: UUID())
    let project = UUID()
    try FileManager.default.createDirectory(
        at: fixture.root.appendingPathComponent("workspaces/app"), withIntermediateDirectories: true)
    _ = try await fixture.runtime.execute(.link(id: project, folder: "app"))
    let data = Data(#"{"tasks":[]}"#.utf8)
    let save = RuntimeCommand.saveTaskBoard(project, data: data, revision: nil)
    #expect(!RuntimeCommand.taskBoard(project).mutates)
    #expect(save.mutates)
    _ = try await fixture.runtime.execute(.grant(phone.id, RuntimePermission.invited))
    let revision = try #require(try await fixture.send(save, from: phone).revision)
    let change = RuntimeCommand.saveTaskBoard(project, data: Data("{}".utf8), revision: revision)
    _ = try await fixture.runtime.execute(.grant(phone.id, [.status, .projects]))
    let readOnly = try #require(try await fixture.send(.status, from: phone).status)
    #expect(readOnly.allows(.taskBoards) && !readOnly.allows(.modifyTaskBoards))
    #expect(try await fixture.send(change, from: phone).error != nil)
    #expect(try await fixture.send(.taskBoard(project), from: phone).data == data)
    _ = try await fixture.runtime.execute(.grant(phone.id, [.status, .modify]))
    #expect(try await fixture.send(.taskBoard(project), from: phone).error != nil)
    #expect(try await fixture.send(change, from: phone).error != nil)
}
