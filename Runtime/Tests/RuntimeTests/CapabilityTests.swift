import Foundation
import RuntimeProtocol
import Testing
@testable import RuntimeHost

@Test func runtimeAdvertisesFeaturesIndependentlyOfAccess() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let phone = RuntimeIdentity()
    _ = try await fixture.runtime.bootstrap(phone.id, setup: UUID())
    let admin = try #require(try await fixture.send(.status, from: phone).status)
    #expect(admin.capabilities != nil)
    #expect(!admin.supports(.agentSharedFiles))
    #expect(admin.allows(.agentAvatars))
    #expect(admin.allows(.agentAutomation))
    #expect(admin.allows(.agentMemory) && admin.allows(.subagents))
    #expect(admin.allows(.maintenance) == (await fixture.runtime.canUpdate))
    #expect(admin.invites == true && admin.agentAutomation == true)
    _ = try await fixture.runtime.execute(.grant(phone.id, RuntimePermission.invited))
    let paired = try #require(try await fixture.send(.status, from: phone).status)
    #expect(paired.capabilities == admin.capabilities)
    #expect(paired.allows(.agents) && paired.allows(.conversations))
    #expect(paired.allows(.agentFollowUps))
    #expect(paired.allows(.agentModelSwitching))
    #expect(paired.allows(.agentChatRecovery))
    #expect(paired.allows(.permissionModes))
    #expect(paired.allows(.taskBoards) && paired.allows(.modifyTaskBoards))
    #expect(!paired.allows(.manageAgents) && !paired.allows(.agentAutomation) && !paired.allows(.invites))
    #expect(!paired.allows(.agentMemory) && !paired.allows(.subagents))
    _ = try await fixture.runtime.execute(.grant(phone.id, [.status, .projects]))
    let limited = try #require(try await fixture.send(.status, from: phone).status)
    #expect(limited.supports(.permissionModes) && !limited.allows(.permissionModes))
    #expect(limited.supports(.agentFollowUps) && !limited.allows(.agentFollowUps))
    #expect(limited.supports(.agentModelSwitching) && !limited.allows(.agentModelSwitching))
    #expect(limited.supports(.agentChatRecovery) && !limited.allows(.agentChatRecovery))
}

@Test func runtimeCapabilitiesAreForwardAndBackwardCompatible() throws {
    var status = RuntimeStatus(name: "Test", system: "Linux", architecture: "arm64", version: "1",
        cores: 2, memory: 0, uptime: 0, availableDisk: nil, active: 0, pending: 0,
        installed: [], permissions: Set(RuntimePermission.allCases), lingers: nil)
    func roundTrip() throws -> RuntimeStatus {
        try JSONDecoder().decode(RuntimeStatus.self, from: JSONEncoder().encode(status))
    }
    let legacy = try roundTrip()
    #expect(legacy.allows(.agents) && legacy.allows(.manageAgents))
    #expect(!legacy.allows(.agentProfiles) && !legacy.allows(.invites))
    #expect(!legacy.supports(.agentAvatars))
    #expect(!legacy.supports(.agentSharedFiles))
    #expect(!legacy.supports(.permissionModes))
    #expect(!legacy.supports(.agentFollowUps))
    #expect(!legacy.supports(.agentModelSwitching))
    #expect(!legacy.supports(.agentChatRecovery))
    #expect(!legacy.supports(.agentMemory) && !legacy.supports(.subagents))
    #expect(!legacy.supports(.agentMemoryDatabase))
    #expect(!legacy.supports(.taskBoards) && !legacy.supports(.modifyTaskBoards))
    status.agentAutomation = true
    #expect(try roundTrip().allows(.deleteAgents))
    #expect(try !roundTrip().allows(.subagents))
    status.capabilities = ["agents", "futureFeature"]
    let limited = try roundTrip()
    #expect(limited.allows(.agents))
    #expect(!limited.allows(.manageAgents) && !limited.allows(.deleteAgents))
    status.capabilities = []
    #expect(try !roundTrip().allows(.agents))
}

@Test func agentAvatarStoresOnlyAnAppearanceID() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    var agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "Review", provider: .codex, model: nil)
    let originalPrompt = agent.prompt
    agent.petLookId = "cat-buddy"
    #expect(agent.prompt == originalPrompt)
    _ = try await fixture.runtime.execute(.saveAgent(agent))
    let restarted = try Runtime(root: fixture.root)
    #expect(try await restarted.execute(.agents).agents == [agent])
    agent.petLookId = "/local/path"
    await #expect(throws: RuntimeFailure.self) {
        _ = try await restarted.execute(.saveAgent(agent))
    }
    agent.petLookId = nil
    _ = try await restarted.execute(.saveAgent(agent))
    #expect(try await restarted.execute(.agents).agents == [agent])
}
