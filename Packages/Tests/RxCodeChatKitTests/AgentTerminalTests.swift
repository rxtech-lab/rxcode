import Foundation
import Network
import RuntimeProtocol
import RxCodeCore
import Testing
@testable import RxCodeChatKit

@MainActor
struct AgentTerminalTests {
    private let id = UUID()

    private func terminal(_ request: RuntimeTerminalRequest? = nil) -> RuntimeTerminal {
        var terminal = RuntimeTerminal(id: id, conversation: "chat", title: "Deploy")
        terminal.request = request
        return terminal
    }

    // MARK: Transcript

    @Test func aRemoteReplyShowsItsTerminalsBetweenTheText() throws {
        var run = RuntimeRun(submission: .init(agent: UUID(), provider: .codex, prompt: "Sign in to the registry"))
        run.phase = .running
        let ask = #"{"terminal_id":"\#(id)","kind":"input","message":"Enter the password"}"#
        run.events = [
            .init(id: 1, kind: .text, text: "Opening it."),
            .init(id: 2, kind: .tool, text: "", tool: .init(id: "open", name: "mcp__rxcode-terminal__terminal_open",
                                                            inputJSON: #"{"title":"Registry"}"#)),
            .init(id: 3, kind: .tool, text: "", tool: .init(id: "open", name: "mcp__rxcode-terminal__terminal_open",
                                                            output: "terminal_id: \(id)\nstatus: running", failed: false)),
            .init(id: 4, kind: .tool, text: "", tool: .init(id: "read", name: "mcp__rxcode-terminal__terminal_read")),
            .init(id: 5, kind: .tool, text: "", tool: .init(id: "ask", name: "mcp__rxcode-terminal__terminal_ask", inputJSON: ask)),
            .init(id: 6, kind: .text, text: "You are signed in.")
        ]
        let reply = try #require(run.agentMessages.last)
        #expect(reply.blocks.map { $0.isText } == [true, false, false, true])
        let calls = reply.blocks.compactMap(\.toolCall)
        #expect(calls.map(AgentTerminalTool.card(for:)) == [.opened, .request])
        #expect(calls.map(AgentTerminalTool.terminalID(of:)) == [id, id])
        #expect(AgentTerminalTool.argument("title", of: calls[0]) == "Registry")
        #expect(Set(reply.blocks.map(\.id)).count == 4)
        #expect(reply.blocks.map(\.id) == run.agentMessages.last?.blocks.map(\.id))
        #expect(reply.blocks.first?.id == run.id.uuidString)
    }

    // MARK: Requests

    @Test func aRequestOpensByItselfOnlyOnce() {
        let model = AgentTerminals()
        model.receive([terminal()])
        #expect(model.presented == nil)

        let request = RuntimeTerminalRequest(kind: .input, message: "Password", secret: true)
        model.receive([terminal(request)])
        #expect(model.presented == .init(id: id, asksFirst: true))
        model.presented = nil
        model.receive([terminal(request)])
        #expect(model.presented == nil)
        model.open(id)
        #expect(model.presented == .init(id: id, asksFirst: true))

        model.presented = nil
        model.receive([terminal(.init(kind: .takeover, message: "Choose a region"))])
        #expect(model.presented == .init(id: id, asksFirst: false))
    }

    @Test func anAnswerReachesTheHostAndClearsTheRequest() async throws {
        let model = AgentTerminals()
        let request = RuntimeTerminalRequest(kind: .input, message: "Password", secret: true)
        var sent: RuntimeTerminalAnswer?
        model.perform = {
            if case .answer(_, request: request.id, let answer) = $0 { sent = answer }
            return .init()
        }
        model.receive([terminal(request)])
        try await model.answer(request, in: id, .text("value"))
        #expect(sent == .text("value"))
        #expect(model[id]?.request == nil)
    }

    @Test func aFailedAnswerKeepsTheRequest() async {
        let model = AgentTerminals()
        let request = RuntimeTerminalRequest(kind: .input, message: "Password", secret: true)
        model.perform = { _ in throw URLError(.notConnectedToInternet) }
        model.receive([terminal(request)])
        await #expect(throws: URLError.self) { try await model.answer(request, in: id, .text("value")) }
        #expect(model[id]?.request == request)
    }

    // MARK: Live terminal

    @Test func automaticRepliesAreNotTyped() {
        for reply in ["\u{1b}[?1;2c", "\u{1b}[12;40R", "\u{1b}[0n", "\u{1b}]11;rgb:0000/0000/0000\u{7}", "\u{1b}[?1u"] {
            #expect(AgentTerminalScreen.isAutomaticReply(Data(reply.utf8)), "\(reply.debugDescription)")
        }
        for typed in ["a", "c", "\u{1b}", "\u{1b}[A", "\u{1b}[3~", "\u{1b}[1;5C", "\u{1b}OP", "\u{1b}[200~ls\u{1b}[201~", "\r"] {
            #expect(!AgentTerminalScreen.isAutomaticReply(Data(typed.utf8)), "\(typed.debugDescription)")
        }
    }

    // MARK: Sign-in

    /// The browser on this device reaches the program on the other machine.
    @Test(.timeLimit(.minutes(1))) func aLocalhostReturnCrossesTheConnection() async throws {
        let port = UInt16.random(in: 20_000...40_000)
        let page = try #require(URL(string: "https://login.example/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A\(port)%2Fcallback"))
        let redirect = try #require(LoopbackRedirect(authorization: page))
        let listener = SignInReturnListener()
        defer { listener.stop() }
        var forwarded: [String] = []
        var returned = false
        try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, any Error>) in
            listener.start(redirect) { request in
                forwarded.append(String(decoding: request, as: UTF8.self))
                return Data("HTTP/1.1 200 OK\r\nContent-Length: 9\r\nConnection: close\r\n\r\nSigned in".utf8)
            } ready: {
                ready.resume()
            } returned: {
                returned = true
            } failed: { _ in
                ready.resume(throwing: URLError(.cannotConnectToHost))
            }
        }
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/callback?code=abc&state=xyz"))
        let (body, _) = try await URLSession(configuration: .ephemeral).data(from: url)
        #expect(String(decoding: body, as: UTF8.self) == "Signed in")
        #expect(forwarded.count == 1)
        #expect(forwarded.first?.hasPrefix("GET /callback?code=abc&state=xyz HTTP/1.1") == true)
        while !returned { try await Task.sleep(for: .milliseconds(50)) }

        // The port is free again once the sign-in has returned.
        await #expect(throws: URLError.self) { try await URLSession(configuration: .ephemeral).data(from: url) }
    }
}
