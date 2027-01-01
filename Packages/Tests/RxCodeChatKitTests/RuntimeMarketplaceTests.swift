import Foundation
import RuntimeProtocol
import RxCodeCore
import Testing
@testable import RxCodeChatKit

@MainActor
struct RuntimeMarketplaceTests {
    private let client = MCPMarketplaceClient()
    private let plugin = MarketplacePlugin(
        name: "review", description: "Catalog summary", author: "Team", category: "development",
        homepage: "", marketplace: "tools", sourceType: .agentSkill, skillPaths: ["skills/review"])

    private func target(
        _ provider: RuntimeProvider = .codex, resources: [RuntimeResource] = [],
        permissions: Set<RuntimePermission> = [.agents], capabilities: Set<RuntimeCapability>? = [.resources, .marketplaceResources]
    ) -> RuntimeMarketplaceTarget {
        let status = RuntimeStatus(
            name: "Build Server", system: "Linux", architecture: "arm64", version: "test", cores: 4, memory: 0,
            uptime: 0, availableDisk: nil, active: 0, pending: 0, installed: [provider], permissions: permissions,
            lingers: nil, capabilities: capabilities)
        return RuntimeMarketplaceTarget(provider: provider, status: status, resources: resources)
    }

    private func entry(
        _ transport: String = "http", config: String = #"{"url":"https://example.test/mcp"}"#,
        auth: String = "none", authConfig: String = "{}"
    ) throws -> MCPMarketplaceClient.Entry {
        let json = """
        {"slug":"tools","title":"Tools","description":"Example","category":"Development","screenshots":[],
         "transport":"\(transport)","config":\(config),"authType":"\(auth)","authConfig":\(authConfig)}
        """
        return try JSONDecoder().decode(MCPMarketplaceClient.Entry.self, from: Data(json.utf8))
    }

    @Test func installUsesInstructionsAndScopesIdentityByProviderAndKind() async throws {
        let provider = RuntimeProvider.acp("gemini")
        let item = try await target(provider).skill(plugin) { requested in
            #expect(requested.id == "tools/review")
            return "Review every change."
        }
        #expect(item.content == "Review every change.")
        #expect(item.provider == provider)
        #expect(item.marketplaceSlug == plugin.id)
        let same = target(provider, resources: [item])
        #expect(same.installed(.skill, slug: plugin.id)?.id == item.id)
        #expect(same.installed(.mcp, slug: plugin.id) == nil)
        #expect(target(.claude, resources: [item]).installed(.skill, slug: plugin.id) == nil)
    }

    @Test func conflictsAndDeniedAccessPreventSkillDownloads() async {
        let manual = RuntimeResource(name: plugin.name, kind: .skill, provider: .codex, content: "Existing")
        let renamed = RuntimeResource(name: "audit", kind: .skill, provider: .codex, content: "Existing", marketplaceSlug: plugin.id)
        for destination in [target(resources: [manual]), target(resources: [renamed]), target(permissions: []), target(capabilities: [])] {
            await #expect(throws: RuntimeFailure.self) {
                try await destination.skill(plugin) { _ in
                    Issue.record("Validation must run before downloading instructions.")
                    return ""
                }
            }
        }
    }

    @Test func legacyRuntimeSupportsInstructionsButRequiresUpgradeForMarketplaceServers() async throws {
        let legacy = target(capabilities: nil)
        let skill = try await legacy.skill(plugin) { _ in "Instructions" }
        #expect(skill.kind == .skill)
        let server = try entry()
        #expect(throws: RuntimeFailure.self) { try legacy.server(server, client: client) }
        #expect(throws: RuntimeFailure.self) { try target(permissions: []).server(server, client: client) }
    }

    @Test func preservesCommandArgumentsAndChecksProviderTransports() throws {
        let launch = try entry("stdio", config: #"{"serverName":"docs","command":"npx","args":["-y","two words"]}"#)
        let item = try target().server(launch, client: client)
        #expect(item.name == "docs" && item.marketplaceSlug == "tools")
        #expect(item.kind == .mcp && item.mcpTransport == .stdio)
        #expect(item.content == "npx\n-y\ntwo words")
        let http = try target().server(entry(), client: client)
        #expect(http.mcpTransport == .http && http.content == "https://example.test/mcp")
        let stream = try entry("sse")
        #expect(throws: RuntimeFailure.self) { try target().server(stream, client: client) }
        let sse = try target(.claude).server(stream, client: client)
        #expect(sse.mcpTransport == .sse && sse.provider == .claude)
    }

    @Test func rejectsUnsafeTransportAndSettingsThatWouldBeLost() throws {
        for item in try [
            entry(config: #"{"url":"http://example.test/mcp"}"#),
            entry(config: #"{"url":"https://example.test/mcp","headers":{"X-Team":"demo"}}"#),
            entry("stdio", config: #"{"command":"npx","args":["one\ntwo"]}"#),
            entry("stdio", config: #"{"command":"npx","env":{"MODE":"dev"}}"#),
            entry("stdio", config: #"{"command":"npx","cwd":"/work"}"#),
            entry(auth: "oauth"), entry(auth: "api_key"), entry(auth: "bearer"),
            entry(authConfig: #"{"fields":[{"key":"tenant","label":"Tenant","target":"header","required":true,"secret":false}]}"#)
        ] {
            #expect(throws: RuntimeFailure.self) { try target().server(item, client: client) }
        }
    }
}

extension RuntimeMarketplaceTests {
    @Test func sharedMarketplaceUsesHostScopeAndKeepsCredentialsSeparate() throws {
        let features: Set<RuntimeCapability> = [.resources, .marketplaceResources, .mcpProxy]
        let gmail = try entry(auth: "bearer")
        let item = try target(.codex, capabilities: features).server(gmail, client: client)
        let other = target(.claude, resources: [item], capabilities: features)
        #expect(other.installed(.mcp, slug: "tools") == item)
        #expect(throws: RuntimeFailure.self) { try other.server(gmail, client: client) }
        #expect(gmail.needsRuntimeConnection)
        #expect(throws: RuntimeFailure.self) { try gmail.runtimeCredentials([:]) }
        let credentials = try gmail.runtimeCredentials(["header:Authorization": "test-token"])
        #expect(credentials.headers == ["Authorization": "Bearer test-token"])
        #expect(!String(decoding: try JSONEncoder().encode(item), as: UTF8.self).contains("test-token"))
        let stream = try target(.codex, capabilities: features).server(entry("sse", auth: "oauth"), client: client)
        #expect(stream.mcpTransport == .sse)
        #expect(throws: RuntimeFailure.self) {
            try target(.codex, permissions: [], capabilities: features).server(gmail, client: client)
        }
    }

    @Test func suggestionsMatchSlugsNamesAndClients() throws {
        let item = try target().server(entry(), client: client)
        #expect(!RuntimeMacItem(id: "one", name: "Other", slug: "tools").missing(from: [item]))
        #expect(!RuntimeMacItem(id: "two", name: "TOOLS").missing(from: [item]))
        #expect(RuntimeMacItem(id: "three", name: "Mail").missing(from: [item]))
        let local = [RuntimeProvider.codex, .claude, .claude, .acp("unknown")].map {
            RuntimeMacItem(id: $0.rawValue, name: $0.name, provider: $0)
        }
        let installed = RuntimeClient(id: .codex, name: "Codex", version: nil, path: "/usr/bin/codex")
        #expect(RuntimeCatalog().suggestions(local, installed: [installed]) == [.claude])
    }
}
