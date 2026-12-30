import Foundation
import RuntimeProtocol
import Testing

@testable import RuntimeTerminals

@Suite("Agent terminals")
struct TerminalTests {
    private struct Reply {
        let fields: [String: String]
        let screen: String
        var terminal_id: String { fields["terminal_id"]! }
        var status: String { fields["status"]! }
        var exit_code: Int? { fields["exit_code"].flatMap(Int.init) }
        var user: String? { fields["user"] }
        var choice: String? { fields["choice"] }
        var id: UUID { UUID(uuidString: terminal_id)! }

        init(_ text: String) {
            let parts = text.components(separatedBy: "\nscreen:\n")
            screen = parts.dropFirst().joined(separator: "\nscreen:\n")
            fields = Dictionary(uniqueKeysWithValues: parts[0].components(separatedBy: "\n").map {
                let field = $0.components(separatedBy: ": ")
                return (field[0], field.dropFirst().joined(separator: ": "))
            })
        }
    }

    private let store = TerminalStore()

    private func host(_ conversation: String = "chat", ask: Double = 20, approve: Bool = true) -> TerminalToolHost {
        TerminalToolHost(
            conversation: conversation,
            launch: { command, directory in
                TerminalLaunch(
                    executable: "/bin/bash", arguments: command.map { ["-c", $0] } ?? ["--norc"],
                    environment: ["PATH": "/usr/bin:/bin:/usr/local/bin", "PS1": "$ "], directory: directory ?? "/tmp")
            },
            approve: { _, _ in approve }, askSeconds: ask)
    }

    private func call(_ tool: TerminalTool, _ arguments: [String: Any], _ host: TerminalToolHost? = nil) async throws
        -> Reply
    {
        let data = try JSONSerialization.data(withJSONObject: arguments)
        return Reply(try await store.call(tool, arguments: data, host: host ?? self.host()))
    }

    private func pending(_ id: UUID) async throws -> RuntimeTerminalRequest {
        for _ in 0..<200 {
            if let request = await store.list(conversation: "chat").first(where: { $0.id == id })?.request {
                return request
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw RuntimeFailure("No request")
    }

    @Test("Schemas are valid JSON")
    func schemas() throws {
        for tool in TerminalTool.allCases {
            let schema = try #require(try JSONSerialization.jsonObject(with: tool.schema) as? [String: Any])
            #expect(schema["type"] as? String == "object")
        }
    }

    @Test("The screen keeps blank lines, wrapped lines and composed characters")
    func screenText() async throws {
        let long = String(repeating: "abcdefghij", count: 13)
        let full = String(repeating: "=", count: 100)
        let reply = try await call(
            .open, ["title": "t", "command": "printf '%s\\n' 'e\u{301} 👍🏽 完了' '' '  \(long)' '\(full)' end"])
        #expect(reply.screen == "e\u{301} 👍🏽 完了\n\n  \(long)\n\(full)\nend")
    }

    @Test("Earlier lines stay readable after the scrollback has dropped lines")
    func longOutput() async throws {
        let opened = try await call(.open, ["title": "t", "command": "seq 1 6000"])
        var reply = opened
        while reply.status != "exited" {
            reply = try await call(.read, ["terminal_id": opened.terminal_id, "wait_seconds": 1])
        }
        reply = try await call(.read, ["terminal_id": opened.terminal_id, "history_lines": 100])
        let lines = reply.screen.components(separatedBy: "\n").compactMap(Int.init)
        #expect(lines.last == 6000)
        #expect(lines.count >= 100)
        #expect(lines == Array((lines.first ?? 0)...6000))
    }

    @Test("A program gets a controlling terminal, its size and its directory")
    func controllingTerminal() async throws {
        let reply = try await call(
            .open, ["title": "t", "directory": "/usr", "command": "echo hi >/dev/tty; stty size </dev/tty; pwd; exit 3"])
        #expect(reply.screen == "hi\n30 100\n/usr")
        #expect(reply.status == "exited")
        #expect(reply.exit_code == 3)
    }

    @Test("A secret reaches the program but never the agent")
    func secret() async throws {
        let opened = try await call(
            .open,
            [
                "title": "t",
                "command": "read -rsp 'Password: ' p </dev/tty; echo; [ \"$p\" = 'hunter 22' ] && echo ok; echo \"got $p\"; sleep 30",
            ])
        #expect(opened.screen == "Password: ")
        async let asked = call(.ask, ["terminal_id": opened.terminal_id, "kind": "input", "message": "Password"])
        let request = try await pending(opened.id)
        #expect(request.secret)
        await #expect(throws: RuntimeFailure.self) {
            try await store.perform(.answer(opened.id, request: request.id, .option(0)))
        }
        _ = try await store.perform(.answer(opened.id, request: request.id, .text("hunter 22")))
        let reply = try await asked
        #expect(reply.user == "answered")
        #expect(reply.screen.contains("ok\ngot [hidden]"))
        #expect(!reply.screen.contains("hunter"))
        // Another conversation can't use this terminal.
        await #expect(throws: RuntimeFailure.self) {
            _ = try await call(.read, ["terminal_id": opened.terminal_id], host("other"))
        }
        #expect(try await call(.close, ["terminal_id": opened.terminal_id]).status == "exited")
    }

    @Test("A late answer reaches the agent")
    func lateAnswer() async throws {
        let opened = try await call(.open, ["title": "t"])
        let first = try await call(
            .ask, ["terminal_id": opened.terminal_id, "kind": "choice", "message": "m", "options": ["a", "b"]],
            host(ask: 0.2))
        #expect(first.user == "waiting")
        #expect(first.status == "waiting_for_user")
        _ = try await store.perform(.answer(opened.id, request: try await pending(opened.id).id, .option(1)))
        let later = try await call(.read, ["terminal_id": opened.terminal_id, "wait_for_user": true])
        #expect(later.choice == "b")
        let sent = try await call(
            .send, ["terminal_id": opened.terminal_id, "text": "echo $((20+22))", "keys": ["enter"]])
        #expect(sent.screen.contains("\n42\n"))
        await #expect(throws: RuntimeFailure.self) {
            _ = try await call(.send, ["terminal_id": opened.terminal_id, "keys": ["hyper"]])
        }
        await store.closeAll()
    }

    @Test("A full-screen program can be read and operated, and a viewer can follow")
    func fullScreen() async throws {
        let opened = try await call(
            .open, ["title": "t", "command": "seq 1 500 | less", "wait_seconds": 3])
        #expect(opened.screen.hasPrefix("1\n2\n"))
        let end = try await call(.send, ["terminal_id": opened.terminal_id, "text": "G"])
        #expect(end.screen.contains("\n500"))
        let live = try await store.perform(.output(opened.id, after: 0, wait: false))
        #expect(live.output?.isEmpty == false)
        _ = try await store.perform(.resize(opened.id, .init(columns: 60, rows: 12)))
        let resized = try await store.perform(.output(opened.id, after: live.offset!, wait: true))
        #expect(resized.terminals.first?.size == .init(columns: 60, rows: 12))
        #expect(try await call(.send, ["terminal_id": opened.terminal_id, "text": "q"]).status == "exited")
    }

    @Test("A viewer that fell behind restarts from recent output")
    func restart() async throws {
        let opened = try await call(.open, ["title": "t", "command": "seq 1 90000; sleep 30", "wait_seconds": 10])
        let live = try await store.perform(.output(opened.id, after: 5, wait: false))
        #expect(live.restarted == true)
        #expect(live.output!.count < 400_000)
        #expect(String(decoding: live.output!, as: UTF8.self).hasSuffix("90000\r\n"))
        await store.closeAll()
    }

    @Test("Closing stops the program and its children")
    func stops() async throws {
        let mark = "31.\(Int.random(in: 10_000...99_999))"
        let opened = try await call(.open, ["title": "t"])
        _ = try await call(.send, ["terminal_id": opened.terminal_id, "text": "sleep \(mark)", "keys": ["enter"]])
        _ = try await call(.close, ["terminal_id": opened.terminal_id])
        try await Task.sleep(for: .seconds(1.3))
        let check = try await call(.open, ["title": "t", "command": "ps -eo args | grep -c '[s]leep \(mark)'"])
        #expect(check.screen == "0")
    }

    @Test("A declined command does not start")
    func declined() async throws {
        await #expect(throws: RuntimeFailure.self) {
            _ = try await call(.open, ["title": "t", "command": "true"], host(approve: false))
        }
        #expect(await store.list(conversation: "chat").isEmpty)
    }

    @Test("A localhost sign-in returns through the host")
    func signIn() async throws {
        let port = UInt16.random(in: 20_000...40_000)
        let server = """
            import http.server
            class H(http.server.BaseHTTPRequestHandler):
              def log_message(self, *a): pass
              def do_GET(self):
                if self.path.startswith('/callback'):
                  self.send_response(302); self.send_header('Location', '/success'); self.send_header('Content-Length', '0'); self.end_headers(); print('code', self.path, flush=True)
                else:
                  self.send_response(200); self.end_headers(); self.wfile.write(b'Signed in')
            print('listening', flush=True)
            http.server.HTTPServer(('127.0.0.1', \(port)), H).serve_forever()
            """
        let opened = try await call(
            .open, ["title": "t", "command": "python3 -c \"\(server)\"", "wait_seconds": 15])
        #expect(opened.screen == "listening")
        async let asked = call(
            .ask,
            [
                "terminal_id": opened.terminal_id, "kind": "sign_in", "message": "Sign in",
                "url": "https://example.com/auth?redirect_uri=http%3A%2F%2Flocalhost%3A\(port)%2Fcallback&code_challenge=x",
            ])
        let request = try await pending(opened.id)
        #expect(request.redirect == LoopbackRedirect(authorization: request.url!))
        func visit(_ path: String, host: String) async throws -> String {
            let data = Data("GET \(path) HTTP/1.1\r\nHost: \(host)\r\nConnection: keep-alive\r\n\r\n".utf8)
            let reply = try await store.perform(.signInReturn(opened.id, request: request.id, data))
            return String(decoding: reply.response ?? Data(), as: UTF8.self)
        }
        await #expect(throws: RuntimeFailure.self) { _ = try await visit("/callback?code=1", host: "evil.test") }
        #expect(try await visit("/callback?code=abc", host: "localhost:\(port)").contains("Location: /success"))
        #expect(try await asked.screen.contains("code /callback?code=abc"))
        #expect(try await visit("/success", host: "localhost:\(port)").contains("Signed in"))
        await store.closeAll()
    }

    @Test("Only a loopback return on an unprivileged port is accepted")
    func redirects() {
        func port(_ url: String) -> UInt16? { LoopbackRedirect(authorization: URL(string: url)!)?.port }
        #expect(port("https://a.com/?redirect_uri=http://localhost:1455/auth/callback") == 1455)
        #expect(port("https://a.com/?redirect_uri=http://127.0.0.1:80/") == nil)
        #expect(port("https://a.com/?redirect_uri=http://10.0.0.1:8080/") == nil)
        #expect(port("https://a.com/?redirect_uri=http://localhost.evil.com:8080/") == nil)
        #expect(port("http://a.com/?redirect_uri=http://localhost:8080/") == nil)
    }
}
