import Foundation
import Network
import os
import RuntimeProtocol
import Testing
@testable import RxCodeChatKit

@MainActor
struct RuntimeChatRelayTests {
    private let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .codex, model: nil)

    @Test func directOnlyPairingCannotSendOrLoadAgentMessages() async throws {
        let machine = ExecutionMachine(id: "fixture", direct: URL(string: "http://127.0.0.1:1/runtime"),
                                       relay: nil, name: "Build Server")
        let directory = RuntimeDirectory { _ in
            Issue.record("A direct-only pairing must fail before opening a connection")
            return RuntimeIdentity()
        }
        let submission = RuntimeSubmission(agent: agent.id, provider: agent.provider, prompt: "Hello")
        let turn = RuntimeRun(submission: submission)
        let chat = RuntimeChat(machine: machine, agent: agent, workspace: nil, initial: turn, directory: directory)
        let historyLink = RuntimeChat(machine: machine, agent: nil, workspace: nil, initial: turn, directory: directory)
        #expect(historyLink.requestScope == .agentChat)
        let commands: [RuntimeCommand] = [
            .shareAgentFiles(.init(id: UUID(), agent: agent, caption: "Review", files: [
                .init(ticket: "fixture", key: Data(repeating: 1, count: 32), filename: "photo.png", size: 10)
            ])),
            .submit(submission), .conversations(after: nil, limit: 16), .history(turn.id, after: nil, event: 0, limit: 16),
            .runs, .fetch(turn.id, after: 1), .decide(turn.id, approval: UUID(), allow: true), .interrupt(turn.id)
        ]
        for command in commands {
            do {
                _ = try await chat.chatRequest(command)
                Issue.record("Unexpected direct access to Agent Chat")
            } catch let failure as RuntimeFailure {
                #expect(failure.message.contains("relay"))
            }
        }
    }

    @Test func projectThreadsAndManagementKeepTheirNormalRoute() {
        let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Linux")
        let project = RuntimeWorkspace(id: UUID(), path: "/srv/demo", branch: nil, revision: nil, dirty: false)
        let message = RuntimeSubmission(workspace: project.id, agent: agent.id, provider: agent.provider, prompt: "Build")
        let turn = RuntimeRun(submission: message)
        let chat = RuntimeChat(machine: machine, agent: agent, workspace: project, initial: turn)
        #expect(!chat.requestScope.requiresRelay(for: .submit(message)))
        #expect(!chat.requestScope.requiresRelay(for: .history(turn.id, after: nil, event: 0, limit: 16)))
        #expect(!RuntimeRequestScope.agentChat.requiresRelay(for: .agents))
        #expect(!RuntimeRequestScope.agentChat.requiresRelay(for: .status))
        let speech = RuntimeSubmission(agent: agent.id, provider: agent.provider, prompt: "Transcribed")
        #expect(RuntimeRequestScope.standard.requiresRelay(for: .submit(speech)))
    }

    @Test(.timeLimit(.minutes(1)))
    func agentChatUsesOnlyTheRelayOnASharedConnection() async throws {
        let server = RuntimeIdentity()
        let client = RuntimeIdentity()
        let submission = RuntimeSubmission(agent: agent.id, provider: agent.provider, prompt: "Hello")
        var turn = RuntimeRun(submission: submission)
        turn.conversationID = turn.id
        turn.events = [.init(id: 1, kind: .text, text: "Welcome")]
        let directAttempts = OSAllocatedUnfairLock(initialState: 0)
        let direct = try await listen(webSocket: false) { connection in
            directAttempts.withLock { $0 += 1 }
            connection.cancel()
        }
        defer { direct.cancel() }
        let relay = try await listen(webSocket: true) { [turn] connection in
            connection.start(queue: .global())
            Self.reply(on: connection, server: server, turn: turn)
        }
        defer { relay.cancel() }
        let machine = ExecutionMachine(id: server.id,
            direct: URL(string: "http://127.0.0.1:\(try #require(direct.port).rawValue)/runtime"),
            relay: URL(string: "ws://127.0.0.1:\(try #require(relay.port).rawValue)/ws"), name: "Linux")
        let directory = RuntimeDirectory { _ in client }
        // Pairing again with the relay enabled must replace the old connection.
        let original = ExecutionMachine(id: server.id, direct: machine.direct, relay: nil, name: machine.name)
        await #expect(throws: URLError.self) { try await directory.request(.workspaces, on: original) }
        // Warm the same cached connection with a normal direct-first operation.
        _ = try await directory.request(.workspaces, on: machine)
        let before = directAttempts.withLock { $0 }
        try #require(before > 0)
        let chat = RuntimeChat(machine: machine, agent: agent, workspace: nil, initial: nil, directory: directory)
        let accepted = try await chat.chatRequest(.submit(submission))
        #expect(accepted.runs?.first?.submission == submission)
        for paged in [true, false] {
            let list = try await RuntimeHistory().refreshed(paged: paged, request: chat.chatRequest)
            let history = try await list.personalHistory(for: agent, cached: [], paged: paged, request: chat.chatRequest)
            #expect(history.last?.events.last?.text == "Welcome")
        }
        #expect(directory.routes[machine.id] == "Encrypted relay")
        let reading = await directory.measureRelay(for: machine.id)
        #expect(reading.region == "United States")
        #expect(reading.milliseconds != nil)
        // The server drops the socket during this request. Never try HTTP as a fallback.
        await #expect(throws: URLError.self) { try await chat.chatRequest(.interrupt(turn.id)) }
        #expect(directAttempts.withLock { $0 } == before)
        let offline = await directory.measureRelay(for: machine.id)
        #expect(offline.region == nil && offline.milliseconds == nil)
    }

    private func listen(webSocket: Bool, accept: @escaping @Sendable (NWConnection) -> Void) async throws -> NWListener {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        if webSocket {
            let options = NWProtocolWebSocket.Options()
            options.autoReplyPing = true
            options.setClientRequestHandler(.global()) { _, _ in
                .init(status: .accept, subprotocol: nil, additionalHeaders: [("X-Relay-Region", "United States")])
            }
            parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        }
        let listener = try NWListener(using: parameters)
        let ready = AsyncThrowingStream<Void, Error>.makeStream()
        listener.newConnectionHandler = accept
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.continuation.finish()
            case .failed(let error): ready.continuation.finish(throwing: error)
            default: break
            }
        }
        listener.start(queue: .global())
        for try await _ in ready.stream {}
        return listener
    }

    private nonisolated static func reply(on connection: NWConnection, server: RuntimeIdentity, turn: RuntimeRun) {
        connection.receiveMessage { data, context, _, _ in
            if let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata, metadata.opcode == .ping {
                // Network automatically replied to the control frame.
                Self.reply(on: connection, server: server, turn: turn)
                return
            }
            guard let data else { connection.cancel(); return }
            do {
                let envelope = try JSONDecoder().decode(RuntimeEnvelope.self, from: data)
                let packet = try server.open(envelope, as: RuntimeCommand.self)
                var reply = RuntimeReply()
                switch packet.body {
                case .workspaces: reply.workspaces = []
                case .submit(let message) where message == turn.submission: reply.runs = [turn]
                case .conversations:
                    reply.conversations = RuntimeConversation.group([turn])
                    reply.cursor = .init(epoch: UUID(), revision: 1)
                case .runs, .fetch, .history: reply.runs = [turn]
                case .interrupt:
                    connection.cancel()
                    return
                default: throw RuntimeFailure("Unexpected relay request")
                }
                let bytes = try JSONEncoder().encode(server.seal(reply, to: envelope.from, request: packet.id))
                let metadata = NWProtocolWebSocket.Metadata(opcode: .binary)
                let context = NWConnection.ContentContext(identifier: "reply", metadata: [metadata])
                connection.send(content: bytes, contentContext: context, isComplete: true, completion: .idempotent)
                Self.reply(on: connection, server: server, turn: turn)
            } catch {
                Issue.record(error)
                connection.cancel()
            }
        }
    }
}
