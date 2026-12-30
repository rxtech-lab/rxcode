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
        (.sse, "https://example.org/sse"),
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
func marketplaceMCPLaunch(_ provider: RuntimeProvider) throws {
    let transport: RuntimeResource.MCPTransport = provider == .claude ? .sse : .http
    let remote = RuntimeResource(
        name: "remote", kind: .mcp, provider: provider, content: "https://example.org/mcp",
        marketplaceSlug: "remote", mcpTransport: transport)
    let local = RuntimeResource(name: "local", kind: .mcp, provider: provider, content: "/bin/echo\none argument")
    let (contained, mounts) = Runtime.contained(remote)
    #expect(contained == remote && mounts.isEmpty)
    let client = AgentProcess(executable: URL(fileURLWithPath: "/bin/echo"), directory: URL(fileURLWithPath: "/"),
        submission: .init(provider: provider, prompt: "test"), instructions: "", resume: nil)
    try client.apply([remote, local], provider: provider)
    let args = client.arguments
    switch provider {
    case .codex:
        #expect(args.contains(#"mcp_servers.remote.url="https://example.org/mcp""#))
        #expect(args.contains(#"mcp_servers.local.command="/bin/echo""#))
        #expect(args.contains(#"mcp_servers.local.args=["one argument"]"#))
    case .claude, .opencode:
        let json = try #require(provider == .claude ? args.last : client.environment["OPENCODE_CONFIG_CONTENT"])
        let payload = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: [String: AgentProcess.Object]])
        let servers = try #require(payload[provider == .claude ? "mcpServers" : "mcp"])
        #expect(servers["remote"]?["url"] as? String == remote.content)
        #expect(servers["remote"]?["type"] as? String == (provider == .claude ? "sse" : "remote"))
        #expect(servers["local"]?["command"] != nil)
    case .acp:
        #expect(client.mcpServers.first?["url"] as? String == remote.content)
        #expect(client.mcpServers.first?["type"] as? String == "http")
        #expect(client.mcpServers.last?["command"] as? String == "/bin/echo")
    }
}

@Test(arguments: [true, false])
func marketplaceChecksACPCapabilities(_ supported: Bool) async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let provider = RuntimeProvider.acp("demo")
    let file = try f.client(
        "demo",
        """
        \(Fixture.rpcReply)
        read -r init
        rpc_reply "$init" '{"agentCapabilities":{"mcpCapabilities":{"sse":\(supported)}}}'
        read -r new
        case "$new" in *'"type":"sse"'*) ;; *) exit 1 ;; esac
        rpc_reply "$new" '{"sessionId":"demo"}'
        read -r prompt
        rpc_reply "$prompt" '{"stopReason":"end_turn"}'
        """)
    var settings = ClientSettings()
    settings.release = .init(name: "Demo", version: "1", executable: file, arguments: [], environment: [:])
    try await f.runtime.save(settings, for: provider)
    let server = RuntimeResource(name: "docs", kind: .mcp, provider: provider, content: "https://example.org/sse",
        marketplaceSlug: "docs", mcpTransport: .sse)
    _ = try await f.runtime.execute(.configure(server))
    let id = try await f.start(try await f.agent(provider))
    let run = try await f.wait(id, for: supported ? .completed : .failed)
    if !supported { #expect(run.failure?.contains("does not support SSE") == true) }
}
