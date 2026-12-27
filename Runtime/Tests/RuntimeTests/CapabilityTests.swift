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
    #expect(admin.allows(.agentAutomation))
    #expect(admin.allows(.maintenance) == (await fixture.runtime.canUpdate))
    #expect(admin.invites == true && admin.agentAutomation == true)
    _ = try await fixture.runtime.execute(.grant(phone.id, RuntimePermission.invited))
    let paired = try #require(try await fixture.send(.status, from: phone).status)
    #expect(paired.capabilities == admin.capabilities)
    #expect(paired.allows(.agents) && paired.allows(.conversations))
    #expect(!paired.allows(.manageAgents) && !paired.allows(.agentAutomation) && !paired.allows(.invites))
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
    status.agentAutomation = true
    #expect(try roundTrip().allows(.deleteAgents))
    status.capabilities = ["agents", "futureFeature"]
    let limited = try roundTrip()
    #expect(limited.allows(.agents))
    #expect(!limited.allows(.manageAgents) && !limited.allows(.deleteAgents))
    status.capabilities = []
    #expect(try !roundTrip().allows(.agents))
}
