import RuntimeProtocol
@testable import RxCodeChatKit
import RxCodeCore
import SwiftUI
import XCTest
@testable import RxCode

extension RemoteRuntimeChatTests {
    private func sharingStatus() -> RuntimeStatus {
        RuntimeStatus(name: "Build Server", system: "Linux", architecture: "arm64", version: "test",
                      cores: 8, memory: 0, uptime: 0, availableDisk: nil, active: 0, pending: 0,
                      installed: [.codex, .claude, .acp("gemini-cli")], permissions: [.agents, .status], lingers: nil,
                      capabilities: [.resources, .resourceRevisions, .marketplaceResources, .skillBundles])
    }

    func testRuntimeSharingRejectsCredentialsAndLocalScopes() {
        let server = MCPServerRecord(name: "docs", transport: .http, url: "https://docs.example.org/mcp")
        let stdio = MCPServerRecord(name: "helper", transport: .stdio, command: "docs-mcp", args: ["--stdio"])
        XCTAssertEqual(RuntimeShareSource.server(server, for: .codex, authenticated: false).content, server.url)
        XCTAssertEqual(RuntimeShareSource.server(stdio, for: .claude, authenticated: false).content, "docs-mcp\n--stdio")
        XCTAssertNotNil(RuntimeShareSource.server(server, for: .codex, authenticated: true).problem)
        for endpoint in ["https://user:pass@example.org/mcp", "https://api.example.org/private-key",
                         "https://localhost/mcp", "https://127.0.0.1/mcp", "http://docs.example.org/mcp",
                         "https://docs.example.org/mcp?token=fixture", "https://docs.example.org/#fragment"] {
            var unsafe = server
            unsafe.url = endpoint
            let source = RuntimeShareSource.server(unsafe, for: .codex, authenticated: false)
            XCTAssertNotNil(source.problem)
            XCTAssertTrue(source.content.isEmpty)
        }
        let blocked: [(inout MCPServerRecord) -> Void] = [
            { $0.args += ["--token", "fixture"] }, { $0.command = "/opt/homebrew/bin/bridge" },
            { $0.name = "rxcode-ide" }, { $0.cwd = "/Users/example" }, { $0.headers["X-Test"] = "fixture" },
            { $0.env["TOKEN"] = "fixture" }, { $0.bearerTokenEnvVar = "TOKEN" },
            { $0.projectOverrides["/project"] = .enabled }, { $0.disabledAgentIDs = ["agent"] },
            { $0.isGloballyEnabled = false }
        ]
        for edit in blocked {
            var unsafe = stdio
            edit(&unsafe)
            let source = RuntimeShareSource.server(unsafe, for: .codex, authenticated: false)
            XCTAssertNotNil(source.problem)
            XCTAssertTrue(source.content.isEmpty)
        }

        var skill = MarketplacePluginRecord(name: "review", marketplace: "demo", marketplaceSource: nil)
        for text in ["API_KEY=fixture", "Bearer fixture",
                     "ide__search", String(repeating: "x", count: 64_001)] {
            skill.instructions = text
            XCTAssertTrue(RuntimeShareSource.skill(skill, for: .codex).content.isEmpty)
        }
        skill.instructions = "Check tests."
        skill.skillPaths = ["a", "b"]
        XCTAssertNotNil(RuntimeShareSource.skill(skill, for: .codex).problem)
    }

    func testRuntimeSharingKeepsRemoteEditsAndSupportsLegacyCopy() async throws {
        var status = sharingStatus()
        let defaults = WorkspaceDefaults(workspaceID: "runtime-tests-\(UUID())")
        var skill = MarketplacePluginRecord(name: "review", marketplace: "demo", marketplaceSource: nil,
                                            instructions: "Review the selected branch.")
        func plan(_ existing: [RuntimeResource] = [], machine: String = "host") -> RuntimeSharePlan {
            .init(source: .skill(skill, for: .codex), machine: machine, provider: .codex,
                  status: status, installed: existing, defaults: defaults)
        }
        let create = plan()
        XCTAssertNil(create.problem)
        guard case .editResource(let id, let resource?, nil) = try create.command(.save(nil)) else {
            return XCTFail("Expected guarded copy")
        }
        XCTAssertNotNil(plan([resource]).problem)
        let receipt = RuntimeSharePlan.Receipt(id: id, revision: try resource.revision(), local: create.source.revision)
        defaults.set(try JSONEncoder().encode(receipt), for: create.receiptKey)
        defer { defaults.set(nil as Data?, for: create.receiptKey) }
        XCTAssertTrue(plan([resource]).current)
        XCTAssertNotNil(plan([resource], machine: "other").problem)
        skill.instructions = "**Review checklist**\n\n- Check the test coverage.\n- Summarize any regressions."
        let changed = plan([resource])
        XCTAssertFalse(changed.current)
        XCTAssertNil(changed.problem)
        guard case .editResource(let key, let replacement?, let revision?) = try changed.command(.save(nil)) else {
            return XCTFail("Expected guarded update")
        }
        XCTAssertEqual(key, id)
        XCTAssertEqual(replacement.content, skill.instructions)
        XCTAssertEqual(revision, receipt.revision)
        guard case .editResource(id, nil, revision) = try changed.command(.remove) else {
            return XCTFail("Expected guarded removal")
        }
        var independent = resource
        independent.enabled = false
        XCTAssertThrowsError(try plan([independent]).command(.save(nil)))
        XCTAssertThrowsError(try plan([independent]).command(.remove))
        status.capabilities = nil
        guard case .configure = try plan().command(.save(nil)) else { return XCTFail("Legacy copy") }
        XCTAssertThrowsError(try plan([resource]).command(.remove))
        status.capabilities = []
        XCTAssertThrowsError(try plan().command(.save(nil)))

        let view = NavigationStack {
            RuntimeShareReview(plan: changed, machine: "Build Server") { _ in XCTFail("Preview must not transfer anything") }
        }
        .frame(width: 620, height: 590)
        .background(ClaudeTheme.background)
        try await captureRuntimeView(view, name: "macOS Share to Runtime")
    }

    func testRuntimeSharingReadsOnlyCompleteAndPortableSkillFolders() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let templates = root.appendingPathComponent("templates", isDirectory: true)
        try files.createDirectory(at: templates, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let text = "Read templates/review.txt before reviewing the branch."
        let instructions = root.appendingPathComponent("SKILL.md")
        let template = templates.appendingPathComponent("review.txt")
        try Data(text.utf8).write(to: instructions)
        func read() throws -> RuntimeSkillBundle { try RuntimeSkillFolder.read(root, instructions: text) }
        XCTAssertThrowsError(try read())
        try Data("Check the tests.".utf8).write(to: template)
        let bundle = try read()
        XCTAssertEqual(bundle.files.map(\.path), ["SKILL.md", "templates/review.txt"])
        XCTAssertThrowsError(try RuntimeSkillFolder.read(root, instructions: "Different instructions"))

        let skill = MarketplacePluginRecord(name: "review", marketplace: "demo", marketplaceSource: nil,
                                            instructions: text)
        let defaults = WorkspaceDefaults(workspaceID: "runtime-tests-\(UUID())")
        let source = RuntimeShareSource.skill(skill, for: .codex)
        XCTAssertTrue(source.needsFolder)
        var status = sharingStatus()
        status.capabilities?.remove("skillBundles")
        func plan(_ installed: [RuntimeResource] = []) -> RuntimeSharePlan {
            .init(source: source, machine: "fixture", provider: .codex, status: status,
                  installed: installed, defaults: defaults)
        }
        XCTAssertThrowsError(try plan().command(.save(bundle)))
        status.capabilities?.insert("skillBundles")
        XCTAssertThrowsError(try plan().command(.save(nil)))
        guard case .editResource(let key, var proposed?, nil) = try plan().command(.save(bundle)) else {
            return XCTFail("Expected a bundle")
        }
        XCTAssertEqual(proposed.skillBundle, bundle)
        proposed.previousSkillRevision = "previous"
        let receipt = RuntimeSharePlan.Receipt(id: key, revision: try proposed.revision(), local: source.revision)
        let receiptKey = plan().receiptKey
        defaults.set(try JSONEncoder().encode(receipt), for: receiptKey)
        defer { defaults.set(nil as Data?, for: receiptKey) }
        guard case .rollbackSkill(key, receipt.revision) = try plan([proposed]).command(.rollback) else {
            return XCTFail("Expected guarded rollback")
        }

        let link = root.appendingPathComponent("link.txt")
        try files.createSymbolicLink(at: link, withDestinationURL: template)
        XCTAssertThrowsError(try read())
        try files.removeItem(at: link)
        try files.linkItem(at: template, to: link)
        XCTAssertThrowsError(try read())
        try files.removeItem(at: link)
        for forbidden in ["API_KEY=fixture", "/opt/homebrew/bin/demo", "Bearer fixture", "http://localhost"] {
            try Data(forbidden.utf8).write(to: template)
            XCTAssertThrowsError(try read())
        }
        try Data("Safe".utf8).write(to: template)
        try Data("hidden".utf8).write(to: root.appendingPathComponent(".extra.txt"))
        XCTAssertThrowsError(try read())
    }
}

extension RemoteRuntimeChatTests {
    func testRuntimeMacSuggestionsAndSignIn() async throws {
        let machine = ExecutionMachine(id: "test", direct: nil, relay: nil, name: "Build Server")
        var status = sharingStatus()
        status.capabilities?.insert(RuntimeCapability.mcpProxy.rawValue)
        let mail = RuntimeMacItem(id: "mail", name: "Gmail", slug: "gmail")
        var server = RuntimeResource(name: "docs", kind: .mcp, provider: .codex, content: "https://example.org/mcp",
                                     marketplaceSlug: "docs", mcpTransport: .http)
        server.mcpConnectionID = UUID()
        server.mcpRequiresSignIn = true
        XCTAssertTrue(mail.missing(from: [server]))
        XCTAssertFalse(RuntimeMacItem(id: "d", name: "Docs").missing(from: [server]))
        let servers = RemoteConfigurationContent(machine: machine, status: status, online: true, kind: .mcp,
            phase: .ready, resources: [server], suggestions: [mail, .init(id: "calendar", name: "Google Calendar")])
        try await captureRuntimeView(servers.frame(width: 650, height: 470).tint(ClaudeTheme.accent), name: "Mac MCP suggestions")
        let skills = RemoteConfigurationContent(machine: machine, status: status, online: true, kind: .skill,
            phase: .ready, resources: [], suggestions: [.init(id: "a", name: "Code review"), .init(id: "b", name: "Release notes")])
        try await captureRuntimeView(skills.frame(width: 650, height: 410).tint(ClaudeTheme.accent), name: "Mac skill suggestions")
        let agents = RuntimeClientsView(machine: machine,
            clients: [.init(id: .codex, name: "Codex", version: "1.0", path: "/usr/bin/codex", configured: true)],
            architecture: "arm64", installing: false, reload: {}, account: { _, _ in }, install: { _, _ in },
            uninstall: { _ in }, local: [.init(id: "claude", name: "Claude Code", provider: .claude)],
            fetchCatalog: { _ in RuntimeCatalog() })
        try await captureRuntimeView(agents.frame(width: 680, height: 390).background(ClaudeTheme.background).tint(ClaudeTheme.accent), name: "Mac agent suggestions")
        let empty = RemoteConfigurationContent(machine: machine, status: status, online: true, kind: .mcp,
            phase: .ready, resources: [], suggestions: [mail, .init(id: "calendar", name: "Google Calendar")])
        try await captureRuntimeView(empty.frame(width: 650, height: 410).tint(ClaudeTheme.accent), name: "Mac first MCP install")
        let json = """
            {"slug":"gmail","title":"Gmail","description":"Mail","category":"Email","screenshots":[],
             "transport":"http","config":{"url":"https://example.org/mcp"},"authType":"bearer","authConfig":{}}
            """
        let entry = try JSONDecoder().decode(MCPMarketplaceClient.Entry.self, from: Data(json.utf8))
        let target = RuntimeMarketplaceTarget(provider: .codex, status: status, resources: [])
        let setup = RuntimeMCPSetup(item: try target.server(entry, client: .init()), entry: entry)
        let gmail = RuntimeMCPConnection(machine: machine, setup: setup) { _ in XCTFail("Unexpected install") }
        try await captureRuntimeView(gmail.frame(width: 610, height: 520), name: "Mac bearer authentication")
        let connection = RuntimeMCPConnection(machine: machine, setup: .init(item: server, existing: true)) { _ in
            XCTFail("Preview must not connect.")
        }
        try await captureRuntimeView(connection.frame(width: 610, height: 540), name: "Runtime MCP sign in")
    }
}
