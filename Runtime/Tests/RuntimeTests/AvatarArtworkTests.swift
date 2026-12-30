import Foundation
import RuntimeProtocol
import Testing
@testable import RuntimeHost

struct AvatarArtworkTests {
    private let portrait = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!

    @Test func artworkSurvivesRestartAndIsScopedToTheCurrentAgent() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        var first = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .codex, model: nil)
        first.petLookId = "portrait"
        let saved = try await fixture.runtime.execute(.saveAgentWithArtwork(first, expectedMemory: nil, png: portrait))
        let revision = try #require(saved.agents?.first?.avatarRevision)
        let host = try Runtime(root: fixture.root)
        let read = RuntimeCommand.agentArtwork(first.id, revision: revision)
        #expect(try await host.execute(read).data == portrait)
        var second = RuntimeAgent(id: UUID(), name: "Planner", instructions: "", provider: .codex, model: nil)
        second.petLookId = first.petLookId
        second.avatarRevision = revision
        _ = try await host.execute(.saveAgent(second))
        await #expect(throws: RuntimeFailure.self) {
            _ = try await host.execute(.agentArtwork(second.id, revision: revision))
        }
        first.memory = "New notes"
        _ = try await host.execute(.saveAgent(first))
        #expect(try await host.execute(read).data == portrait)
        let change = RuntimeCommand.saveAgentLook(first.id, expectedLook: first.petLookId, expectedRevision: revision,
                                                   look: "dog-buddy", png: nil)
        let changed = try await host.execute(change)
        #expect(changed.agents?.first?.memory == first.memory)
        #expect(changed.agents?.first?.avatarRevision == nil)
        await #expect(throws: RuntimeFailure.self) { _ = try await host.execute(change) }
        await #expect(throws: RuntimeFailure.self) { _ = try await host.execute(read) }
        #expect(!FileManager.default.fileExists(atPath: await host.avatarFile(revision).path))
    }

    @Test func profileEditorPreservesConcurrentArtworkButRejectsConflictingEdits() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let phone = RuntimeIdentity()
        _ = try await fixture.runtime.bootstrap(phone.id, setup: UUID())
        let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .codex, model: nil)
        _ = try await fixture.runtime.execute(.saveAgent(agent))
        var editor = RuntimeAgent(id: agent.id, name: agent.name, instructions: "", provider: .claude, model: "sonnet")
        editor.avatarBaseline = .init(look: nil, revision: nil)
        let change = try await fixture.runtime.execute(
            .saveAgentLook(agent.id, expectedLook: nil, expectedRevision: nil, look: "custom", png: portrait))
        let revision = try #require(change.agents?.first?.avatarRevision)
        let reply = try await fixture.send(.saveAgentProfile(editor, expectedMemory: nil), from: phone)
        let saved = try #require(reply.agents?.first)
        #expect(saved.model == "sonnet")
        #expect(saved.petLookId == "custom" && saved.avatarRevision == revision)
        #expect(saved.avatarBaseline == nil)
        editor.petLookId = "cat-buddy"
        #expect(try await fixture.send(.saveAgentProfile(editor, expectedMemory: nil), from: phone).error != nil)
        editor.petLookId = "custom"
        editor.avatarBaseline = .init(look: "custom", revision: revision)
        let newer = try await fixture.runtime.execute(
            .saveAgentLook(agent.id, expectedLook: "custom", expectedRevision: revision, look: "custom", png: portrait))
        let newest = try #require(newer.agents?.first?.avatarRevision)
        let stale = RuntimeCommand.saveAgentWithArtwork(editor, expectedMemory: nil, png: portrait)
        #expect(try await fixture.send(stale, from: phone).error != nil)
        #expect(try await fixture.send(.agentArtwork(agent.id, revision: newest), from: phone).data == portrait)
        _ = try await fixture.runtime.execute(.removeAgent(agent.id))
        #expect(try await fixture.send(stale, from: phone).error != nil)
    }

    @Test func artworkRequiresReadAndEditAccessAndRejectsInvalidImages() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let phone = RuntimeIdentity()
        _ = try await fixture.runtime.bootstrap(phone.id, setup: UUID())
        var agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .codex, model: nil)
        agent.petLookId = "custom"
        let save = RuntimeCommand.saveAgentWithArtwork(agent, expectedMemory: nil, png: portrait)
        let saved = try await fixture.send(save, from: phone)
        let revision = try #require(saved.agents?.first?.avatarRevision)
        let read = RuntimeCommand.agentArtwork(agent.id, revision: revision)
        var tooWide = portrait
        tooWide[18] = 1
        for invalid in [tooWide, portrait.dropLast(), Data(count: RuntimeAvatarArtwork.maximumBytes + 1)] {
            let bad = RuntimeCommand.saveAgentWithArtwork(agent, expectedMemory: nil, png: invalid)
            #expect(try await fixture.send(bad, from: phone).error != nil)
        }
        _ = try await fixture.runtime.execute(.grant(phone.id, [.projects]))
        #expect(try await fixture.send(read, from: phone).data == portrait)
        #expect(try await fixture.send(save, from: phone).error != nil)
        _ = try await fixture.runtime.execute(.grant(phone.id, [.status]))
        #expect(try await fixture.send(read, from: phone).error != nil)
        _ = try await fixture.runtime.execute(.removeAgent(agent.id))
        #expect(!FileManager.default.fileExists(atPath: await fixture.runtime.avatarFile(revision).path))
    }
}
