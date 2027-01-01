import Foundation
import RuntimeProtocol
import Testing

@testable import RuntimeHost

@Test func marketplaceResourceCompatibilityAndPermissions() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let key = RuntimeIdentity()
    _ = try await f.runtime.bootstrap(key.id, setup: UUID())
    var status = try #require(try await f.send(.status, from: key).status)
    #expect(status.allows(.marketplaceResources))
    status.capabilities = nil
    #expect(!status.supports(.marketplaceResources))

    let legacy = """
        {"id":"\(UUID())","kind":"mcp","name":"local","enabled":true,"provider":"claude","content":"/bin/sh"}
        """
    let command = try JSONDecoder().decode(RuntimeResource.self, from: Data(legacy.utf8))
    #expect(command.mcpTransport == nil && command.marketplaceSlug == nil)
    let skill = RuntimeResource(
        name: "notes", kind: .skill, provider: .codex, content: "Summarize.", marketplaceSlug: "tools/notes")
    let service = RuntimeResource(
        name: "docs", kind: .mcp, provider: .codex, content: "https://example.org/docs",
        marketplaceSlug: "docs", mcpTransport: .http)
    for item in [command, skill, service] {
        #expect(try await f.send(.configure(item), from: key).error == nil)
    }
    let restarted = try Runtime(root: f.root)
    #expect(try await restarted.execute(.resources).resources == [service, command, skill])
    _ = try await f.runtime.execute(.grant(key.id, [.status]))
    #expect(try await f.send(.status, from: key).status?.allows(.marketplaceResources) == false)
    #expect(try await f.send(.configure(service), from: key).error != nil)
    #expect(try await f.send(.removeResource(skill.id), from: key).error != nil)
}

@Test func marketplaceValidatesRemoteResources() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let item = RuntimeResource(
        name: "docs", kind: .mcp, provider: .codex, content: "echo\none argument\n/data",
        marketplaceSlug: "docs", mcpTransport: .stdio)
    _ = try await f.runtime.execute(.configure(item))
    let saved = try #require(try await f.runtime.execute(.resources).resources?.first)
    let command = try #require(Workspace.executable("echo"))
    #expect(saved.content == "\(command.path)\none argument\n/data")
    #expect(Runtime.contained(saved).1.isEmpty)

    let invalid: [(RuntimeResource.MCPTransport, String)] = [
        (.stdio, "echo command"), (.stdio, "../bin/echo"), (.stdio, "echo\n\0"), (.stdio, "missing-executable-123"),
        (.stdio, f.root.path),
        (.http, "http://example.org"), (.http, "https://user:password@example.org"), (.http, "https://"),
        (.http, "https://example.org\nmore"), (.http, "https://example.org/#anchor"),
        (.sse, "http://example.org/sse"),
    ]
    for (transport, content) in invalid {
        let bad = RuntimeResource(
            id: item.id, name: "docs", kind: .mcp, provider: .codex, content: content, mcpTransport: transport)
        await #expect(throws: RuntimeFailure.self) { _ = try await f.runtime.execute(.configure(bad)) }
    }
    #expect(try await f.runtime.execute(.resources).resources == [saved])
}

@Test func marketplaceSkillsFollowTheSelectedProvider() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    _ = try f.client(
        "opencode",
        """
        \(Fixture.rpcReply)
        read -r init
        rpc_reply "$init" '{}'
        read -r new
        rpc_reply "$new" '{"sessionId":"demo"}'
        read -r prompt
        printf '%s' "$prompt" > received
        rpc_reply "$prompt" '{"stopReason":"end_turn"}'
        """)
    let agent = try await f.agent(.opencode)
    var skill = RuntimeResource(
        name: "notes", kind: .skill, provider: .opencode, content: "First instruction\nSecond instruction",
        marketplaceSlug: "tools/notes")
    let other = RuntimeResource(
        name: skill.name, kind: .skill, provider: .codex, content: "Other provider", marketplaceSlug: skill.marketplaceSlug)
    _ = try await f.runtime.execute(.configure(skill))
    _ = try await f.runtime.execute(.configure(other))
    let duplicate = RuntimeResource(
        name: "another", kind: .skill, provider: skill.provider, content: skill.content, marketplaceSlug: skill.marketplaceSlug)
    await #expect(throws: RuntimeFailure.self) { _ = try await f.runtime.execute(.configure(duplicate)) }

    func prompt() async throws -> String {
        _ = try await f.wait(try await f.start(agent), for: .completed)
        let file = f.root.appendingPathComponent("agents/\(agent.id.uuidString)/received")
        let frame = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? AgentProcess.Object)
        let params = try #require(frame["params"] as? AgentProcess.Object)
        let parts = try #require(params["prompt"] as? [AgentProcess.Object])
        return try #require(parts.first?["text"] as? String)
    }
    let first = try await prompt()
    #expect(first.contains(skill.content))
    #expect(!first.contains(other.content))
    skill.enabled = false
    _ = try await f.runtime.execute(.configure(skill))
    let second = try await prompt()
    #expect(second.hasSuffix("hello"))
    #expect(!second.contains(skill.content) && !second.contains(other.content))
    _ = try await f.runtime.execute(.removeResource(skill.id))
    #expect(try await f.runtime.execute(.resources).resources == [other])
}

@Test(arguments: [RuntimeProvider.codex, .claude, .opencode, .acp("test")])
func marketplaceMCPLaunch(_ provider: RuntimeProvider) async throws {
    let f = try Fixture(terminalAdapter: "#!/bin/sh\nexit 1")
    defer { f.cleanup() }
    let remote = RuntimeResource(name: "remote", kind: .mcp, provider: .codex,
        content: "https://example.org/sse", mcpTransport: .sse)
    _ = try await f.runtime.execute(.configure(remote))
    #expect(await f.runtime.activeServers(for: provider) == [remote])
    let bridge = try ToolBridge(name: "rxcode-ide", socket: ToolBridge.memorySocket(UUID(), under: f.root),
        adapter: f.root.appendingPathComponent("rxcode-service"), tools: RuntimeMCP.tools) { _, _ in "" }
    defer { bridge.stop() }
    let client = AgentProcess(executable: URL(fileURLWithPath: "/bin/echo"), directory: f.root,
        submission: .init(provider: provider, prompt: "test"), instructions: "", resume: nil)
    try client.apply([bridge], provider: provider)
    let launch = "\(client.arguments) \(client.environment) \(client.mcpServers)"
    #expect(launch.contains("rxcode-ide") && launch.contains("rxcode-service"))
    #expect(!launch.contains("example.org"))
}

@Test func marketplaceConnectionsArePrivateAndBoundToServer() async throws {
    let f = try Fixture(terminalAdapter: "#!/bin/sh\nexit 1")
    defer { f.cleanup() }
    let key = RuntimeIdentity()
    _ = try await f.runtime.bootstrap(key.id, setup: UUID())
    #expect(try await f.send(.status, from: key).status?.allows(.mcpProxy) == true)
    var server = RuntimeResource(name: "mail", kind: .mcp, provider: .codex,
        content: "https://example.org/mcp", mcpTransport: .http)
    var secret = RuntimeMCPCredentials()
    secret.headers["Authorization"] = "Bearer private-marker"
    let connect = RuntimeCommand.connectMCP(server, credentials: secret, revision: nil)
    let result = try await f.send(connect, from: key)
    let saved = try #require(result.resources?.first)
    #expect(saved.mcpConnectionID != nil)
    #expect(!String(decoding: try JSONEncoder().encode(result), as: UTF8.self).contains("private-marker"))
    #expect(!String(decoding: try Data(contentsOf: f.root.appendingPathComponent("config.json")), as: UTF8.self).contains("private-marker"))
    let restarted = try Runtime(root: f.root)
    #expect(try await restarted.mcpCredentials(for: saved).headers == secret.headers)
    #expect(try await f.send(connect, from: key).error != nil)
    let duplicate = RuntimeResource(name: "mail", kind: .mcp, provider: .claude, content: "/bin/sh")
    #expect(try await f.send(.configure(duplicate), from: key).error != nil)
    let logout = RuntimeCommand.connectMCP(saved, credentials: nil, revision: try saved.revision())
    let signedOut = try #require(try await f.send(logout, from: key).resources?.first)
    #expect(signedOut.mcpConnectionID == nil && signedOut.mcpRequiresSignIn == true)
    #expect(await f.runtime.activeServers(for: .claude).isEmpty)
    #expect(await f.runtime.state.mcpSecrets?[server.id] == nil)
    _ = try await f.runtime.execute(.connectMCP(signedOut, credentials: secret, revision: try signedOut.revision()))
    server.content = "https://other.example.org/mcp"
    _ = try await f.runtime.execute(.configure(server))
    #expect(await f.runtime.activeServers(for: .claude).isEmpty)
    #expect(await f.runtime.state.mcpSecrets?[server.id] == nil)
    _ = try await f.runtime.execute(.grant(key.id, [.status]))
    #expect(try await f.send(.connectMCP(server, credentials: secret, revision: try server.revision()), from: key).error != nil)
}

@Test(arguments: [false, true]) func marketplaceProxyRoutesStdio(isolated: Bool) async throws {
    let f = try Fixture(isolated: isolated, terminalAdapter: "#!/bin/sh\nexit 1")
    defer { f.cleanup() }
    if isolated { try f.docker() }
    _ = try f.client("opencode", """
        \(Fixture.rpcReply)
        read -r init
        rpc_reply "$init" '{}'
        read -r new
        rpc_reply "$new" '{"sessionId":"s"}'
        read -r prompt
        sleep 12
        """)
    let file = try f.client("tools", """
        \(Fixture.rpcReply)
        read -r init
        rpc_reply "$init" '{}'
        read -r ready
        read -r list
        rpc_reply "$list" '{"tools":[{"name":"lookup","inputSchema":{"type":"object"}}]}'
        read -r call
        case "$call" in *hello*) rpc_reply "$call" '{"content":[{"type":"text","text":"found"}]}' ;; esac
        """)
    let server = RuntimeResource(name: "docs", kind: .mcp, provider: .codex, content: file.path)
    _ = try await f.runtime.execute(.configure(server))
    let id = try await f.start(try await f.agent())
    _ = try await f.wait(id, for: .running)
    let bridge = try #require(await f.runtime.memoryBridges[id])
    func invoke(_ name: String, _ data: Data) async throws -> String {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": name, "arguments": try JSONSerialization.jsonObject(with: data)]]
        let response = try #require(await bridge.respond(to: try JSONSerialization.data(withJSONObject: request)))
        let json = try JSONSerialization.jsonObject(with: response) as? [String: Any]
        let result = try #require(json?["result"] as? [String: Any])
        guard result["isError"] as? Bool == false else { throw RuntimeFailure("Proxy call failed.") }
        return try #require((result["content"] as? [[String: String]])?.first?["text"])
    }
    let found = try await invoke("mcp_search_tools", Data("{}".utf8))
    #expect(found.contains("lookup") && found.contains("docs"))
    let input = Data(#"{"server":"docs","tool":"lookup","arguments":{"q":"hello"}}"#.utf8)
    #expect(try await invoke("mcp_get_tool", input).contains("inputSchema"))
    #expect(try await invoke("mcp_use_tool", input).contains("found"))
    if isolated { #expect(f.dockerLog().contains { $0.hasPrefix("exec -i rxcode-") }) }
    _ = try await f.runtime.execute(.removeResource(server.id))
    await #expect(throws: RuntimeFailure.self) { try await invoke("mcp_use_tool", input) }
    _ = try await f.runtime.execute(.interrupt(id))
}

@Test func marketplaceRefreshesExpiredMCPTokenThroughAdapter() async throws {
    let f = try Fixture(terminalAdapter: #"""
        #!/usr/bin/env python3
        import base64, json, sys, urllib.parse
        assert sys.argv[1:] == ["mcp-http"]
        call = json.load(sys.stdin)
        assert call["url"] == "https://example.org/token"
        assert call["headers"]["Content-Type"] == "application/x-www-form-urlencoded"
        form = urllib.parse.parse_qs(base64.b64decode(call["body"]).decode())
        assert form["refresh_token"] == ["a+b"]
        print(json.dumps({"status":200,"session":"","stream":False}))
        print(json.dumps({"access_token":"new","refresh_token":"rotated","expires_in":3600}))
        """#)
    defer { f.cleanup() }
    let server = RuntimeResource(name: "mail", kind: .mcp, provider: .codex,
                                 content: "https://example.org/mcp", mcpTransport: .http)
    var secret = RuntimeMCPCredentials()
    secret.expiresAt = .distantPast
    secret.clientID = "client"
    secret.tokenEndpoint = URL(string: "https://example.org/token")
    secret.refreshToken = "a+b"
    let reply = try await f.runtime.execute(.connectMCP(server, credentials: secret, revision: nil))
    let saved = try #require(reply.resources?.first)
    let refreshed = try await f.runtime.mcpCredentials(for: saved)
    #expect(refreshed.headers["Authorization"] == "Bearer new")
    let restarted = try Runtime(root: f.root)
    #expect(try await restarted.mcpCredentials(for: saved).refreshToken == "rotated")
}

private func mcpTestAdapter(in root: URL) throws -> URL {
    // Packaging tests use the actual archive binary. Build it locally for standalone Swift tests.
    if let path = ProcessInfo.processInfo.environment["RXCODE_TEST_SERVICE"] {
        return URL(fileURLWithPath: path)
    }
    let adapter = root.appendingPathComponent("rxcode-service")
    let build = Process()
    build.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    build.arguments = ["go", "build", "-buildvcs=false", "-o", adapter.path, "."]
    build.environment = ProcessInfo.processInfo.environment.merging(["CGO_ENABLED": "0"]) { _, new in new }
    build.currentDirectoryURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("service")
    try build.run()
    try #require(Runtime.wait(for: build))
    return adapter
}

@Test(arguments: [RuntimeResource.MCPTransport.http, .sse])
func marketplaceHTTPProxy(_ transport: RuntimeResource.MCPTransport) async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let adapter = try mcpTestAdapter(in: f.root)
    let stub = try f.client("http-stub", #"""
        exec python3 -u - <<'PY'
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
        import json, queue, signal
        signal.signal(signal.SIGTERM, signal.SIG_DFL)
        signal.alarm(30)
        events = queue.Queue()
        class MCP(BaseHTTPRequestHandler):
            def log_message(self, *args): pass
            def event(self, data):
                self.wfile.write(('data: ' + data + '\r\n\r\n').encode())
                self.wfile.flush()
            def do_GET(self):
                self.send_response(200)
                self.send_header('Content-Type', 'text/event-stream')
                self.end_headers()
                self.wfile.write(b'event: endpoint\r\n')
                self.event('/messages')
                while True: self.event(events.get(timeout=10))
            def do_POST(self):
                assert self.headers['Authorization'] == 'Bearer example'
                req = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
                if req['method'] == 'notifications/initialized':
                    self.send_response(202)
                    self.end_headers()
                    return
                if req['method'] == 'initialize':
                    body = {'protocolVersion':'2025-06-18'}
                else:
                    if self.path != '/messages':
                        assert self.headers['Mcp-Session-Id'] == 'test'
                        assert 'key=a%2Bb' in self.path
                    body = {'tools':[{'name':'read'}]}
                response = json.dumps({'jsonrpc':'2.0','id':req['id'],'result':body})
                if self.path == '/messages':
                    events.put(response)
                    self.send_response(202)
                    self.end_headers()
                else:
                    self.send_response(200)
                    self.send_header('Mcp-Session-Id','test')
                    stream = req['method'] != 'initialize'
                    self.send_header('Content-Type','text/event-stream' if stream else 'application/json')
                    self.end_headers()
                    if stream: self.event(response)
                    else: self.wfile.write(response.encode())
        server = ThreadingHTTPServer(('127.0.0.1', 0), MCP)
        print(server.server_port)
        server.serve_forever()
        PY
        """#)
    let process = Process()
    let pipe = Pipe()
    process.executableURL = stub
    process.standardOutput = pipe
    try process.run()
    defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
    let port = try #require(Int(String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)))
    let item = RuntimeResource(name: "test", kind: .mcp, provider: .codex,
        content: "http://127.0.0.1:\(port)/mcp", mcpTransport: transport)
    var credentials = RuntimeMCPCredentials()
    credentials.headers["Authorization"] = "Bearer example"
    credentials.query["key"] = "a+b"
    let client = RuntimeMCP(item: item, credentials: credentials, directory: f.root, container: nil, adapter: adapter)
    let result = try await client.perform(.init("mcp_search_tools", Data("{}".utf8)))
    #expect(String(decoding: result, as: UTF8.self).contains("read"))
}

@Test func marketplaceProjectUsesIDEAndHonorsAsk() async throws {
    let f = try Fixture(terminalAdapter: "#!/bin/sh\nexit 1")
    defer { f.cleanup() }
    let project = UUID()
    try FileManager.default.createDirectory(at: f.root.appendingPathComponent("workspaces/demo"),
                                            withIntermediateDirectories: true)
    _ = try await f.runtime.execute(.link(id: project, folder: "demo"))
    _ = try f.client("claude", "exec sleep 15")
    let server = RuntimeResource(name: "docs", kind: .mcp, provider: .codex, content: "/bin/echo")
    _ = try await f.runtime.execute(.configure(server))
    let submission = RuntimeSubmission(workspace: project, provider: .claude, prompt: "test", permissionMode: .ask)
    let run = try #require(try await f.runtime.execute(.submit(submission)).runs?.first)
    let bridge = try #require(await f.runtime.memoryBridges[run.id])
    #expect(bridge.tools.map(\.name) == ["mcp_search_tools", "mcp_get_tool", "mcp_use_tool"])
    let call = Task {
        await bridge.respond(to: Data(#"{"id":1,"method":"tools/call","params":{"name":"mcp_use_tool","arguments":{"server":"docs","tool":"edit","arguments":{}}}}"#.utf8))
    }
    let approval = try #require(try await f.wait(run.id, for: .waiting).pending)
    #expect(approval.detail.contains("docs / edit"))
    _ = try await f.runtime.execute(.decide(run.id, approval: approval.id, allow: false))
    let result = try #require(await call.value)
    #expect(String(decoding: result, as: UTF8.self).contains("MCP call denied"))
    _ = try await f.runtime.execute(.interrupt(run.id))
}
