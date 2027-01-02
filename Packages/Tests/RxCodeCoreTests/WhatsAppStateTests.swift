import Foundation
import Testing
@testable import RxCodeCore

@Suite("WhatsApp state")
struct WhatsAppStateTests {
    private func decode(_ agent: String, person: String) throws -> WhatsAppState {
        try JSONDecoder().decode(WhatsAppState.self, from: Data("""
        {"state":"connected","receiver":"runtime-1","chatUrl":null,"version":3,"configured":true,"person":\(person),
         "agents":[{"id":"runtime-1","name":"Alex","localId":"local-1","online":true,"kind":"mac","canSend":true\(agent)}],
         "counts":{"pending":1,"processing":0},"somethingNew":{"a":1}}
        """.utf8))
    }

    @Test func findsTheChosenAgentByEitherID() throws {
        let state = try decode(",\"registered\":false", person: #"{"name":"Sam","masked":"••• 9358","extra":true}"#)
        #expect(state.answers("runtime-1") && state.answers("local-1") && !state.answers("local-2"))
        #expect(state.agents[0].registered == false)
        #expect(state.person?.masked == "••• 9358")
    }

    @Test func acceptsServersWithoutRegistration() throws {
        let state = try decode("", person: "null")
        #expect(state.agents[0].registered == nil)
        #expect(state.person == nil)
    }

    @Test func onlyClientsWithRemovableToolsCanAnswer() {
        #expect(AgentProvider.allCases.filter(\.supportsChatOnly) == AgentProvider.allCases.filter { [.claudeCode, .codex, .flowcy, .localAgent].contains($0) })
        #expect(BackendToolPolicy(role: .direct, chatOnly: true).isolatesClientMCP)
    }
}
