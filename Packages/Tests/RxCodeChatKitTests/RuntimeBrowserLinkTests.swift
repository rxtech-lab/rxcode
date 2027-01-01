import Foundation
import RuntimeProtocol
import Testing
@testable import RxCodeChatKit

@MainActor
struct RuntimeBrowserLinkTests {
    /// Stands in for a runtime that a device joins after one poll.
    @MainActor final class Server {
        let machine: ExecutionMachine
        var joining: String?
        var time = Date()
        private(set) var invitation: RuntimeInvitation?
        private(set) var confirmed: [String] = []
        private(set) var cancelled = 0
        private(set) var managementGranted = false
        private var polls = 0

        init(relay: URL? = URL(string: "wss://relay.example/ws"), joining: String?) {
            machine = ExecutionMachine(id: RuntimeIdentity().id, direct: nil, relay: relay, name: "server")
            self.joining = joining
        }

        func answer(_ command: RuntimeCommand) throws -> RuntimeReply {
            var reply = RuntimeReply()
            guard case .invite(let action) = command else { throw RuntimeFailure("Unexpected command") }
            switch action {
            case .open(let direct, let relay):
                invitation = RuntimeInvitation(runtime: machine.id, direct: direct, relay: relay)
                reply.invitation = invitation
            case .poll:
                polls += 1
                if polls == 1 { throw URLError(.timedOut) }
                reply.code = joining.flatMap { invitation?.confirmation(for: $0) }
            case .confirm(_, let code): confirmed.append(code)
            case .confirmWithAgents(_, let code):
                managementGranted = true
                confirmed.append(code)
            case .cancel: cancelled += 1
            }
            return reply
        }

        func pair(_ client: String, manageAgents: Bool = false, delivered: @escaping (String) -> Void = { _ in }) async throws {
            try await RuntimeBrowserLink.pair(
                client, with: machine, manageAgents: manageAgents, request: { try self.answer($0) }, deliver: { delivered($0) },
                pause: { self.time += 60 }, now: { self.time })
        }
    }

    private let browser = RuntimeIdentity().id

    @Test func approvesTheBrowserThatAsked() async throws {
        let server = Server(joining: browser)
        var links: [String] = []
        try await server.pair(browser) { links.append($0) }
        #expect(try links.map { try RuntimeInvitation.parse($0).runtime } == [server.machine.id])
        #expect(server.confirmed == [server.invitation?.confirmation(for: browser)])
        #expect(server.cancelled == 0)
        #expect(!server.managementGranted)
    }

    @Test func managementRequiresExplicitConsentAndMatchingBrowser() async throws {
        let server = Server(joining: browser)
        try await server.pair(browser, manageAgents: true)
        #expect(server.managementGranted)
        let other = Server(joining: RuntimeIdentity().id)
        await #expect(throws: RuntimeFailure.self) { try await other.pair(browser, manageAgents: true) }
        #expect(!other.managementGranted)
    }

    @Test func refusesAnyOtherDevice() async {
        let server = Server(joining: RuntimeIdentity().id)
        await #expect(throws: RuntimeFailure.self) { try await server.pair(browser) }
        #expect(server.confirmed.isEmpty && server.cancelled == 1)
    }

    @Test func givesUpWhenNobodyAnswersAndNeedsARelay() async {
        let silent = Server(joining: nil)
        await #expect(throws: RuntimeFailure.self) { try await silent.pair(browser) }
        #expect(silent.confirmed.isEmpty && silent.cancelled == 1)
        let local = Server(relay: nil, joining: browser)
        await #expect(throws: RuntimeFailure.self) { try await local.pair(browser) }
        #expect(local.invitation == nil)
    }
}
