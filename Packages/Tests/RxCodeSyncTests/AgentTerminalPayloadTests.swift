import Foundation
import RuntimeProtocol
@testable import RxCodeSync
import Testing

struct AgentTerminalPayloadTests {
    private func roundTrip(_ payload: Payload) throws -> Payload {
        try JSONDecoder().decode(Payload.self, from: JSONEncoder().encode(payload))
    }

    @Test func requestsAndResultsRoundTrip() throws {
        let terminal = UUID(), request = UUID()
        guard case .agentTerminalRequest(let sent) = try roundTrip(.agentTerminalRequest(.init(
            sessionID: "session", command: .answer(terminal, request: request, .text("value"))))),
            case .answer(terminal, request: request, .text("value")) = sent.command else {
            Issue.record("The request changed")
            return
        }
        #expect(sent.sessionID == "session")

        var reply = RuntimeTerminalReply(terminals: [.init(id: terminal, conversation: "session", title: "Sign in")])
        reply.output = Data([0x1b, 0x5b, 0x41, 0xff])
        reply.offset = 4
        guard case .agentTerminalResult(let received) = try roundTrip(.agentTerminalResult(.init(id: sent.id, reply: reply))) else {
            Issue.record("The result changed")
            return
        }
        #expect(received.id == sent.id)
        #expect(received.reply?.terminals.first?.id == terminal)
        #expect(received.reply?.output == reply.output)
        #expect(received.error == nil)
    }

    @Test func macsWithoutTerminalsSayNothing() throws {
        var hub = AgentHubSnapshot()
        let old = try JSONEncoder().encode(hub)
        #expect(!String(decoding: old, as: UTF8.self).contains("supportsTerminals"))
        #expect(try JSONDecoder().decode(AgentHubSnapshot.self, from: old).supportsTerminals == nil)
        hub.supportsTerminals = true
        #expect(try JSONDecoder().decode(AgentHubSnapshot.self, from: JSONEncoder().encode(hub)).supportsTerminals == true)
    }
}
