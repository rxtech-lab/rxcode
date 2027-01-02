import AppKit
import SwiftUI
import XCTest
import RxCodeCore
@testable import RxCode

@MainActor
final class MCPConnectionRoutingTests: XCTestCase {
    private var root: URL!
    private var service: MCPService!
    private let project = "/tmp/mcp-routing-project"
    private let bridge = (command: "/usr/bin/true", args: ["bridge"])

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(MCPConfiguration()).write(to: root.appendingPathComponent("mcp.json"))
        service = MCPService(
            baseURL: root,
            claudeService: ClaudeService(cliStore: CLISessionStore(metaStore: SessionMetaStore()))
        )
        try await service.add(spec: spec("broken"), scope: .user, projectPath: nil)
        try await service.add(spec: spec("healthy"), scope: .user, projectPath: nil)
    }

    override func tearDown() async throws {
        service = nil
        try FileManager.default.removeItem(at: root)
    }

    func testFreshConfigurationAndLegacyToolDenials() async throws {
        let file = root.appendingPathComponent("mcp.json")
        try FileManager.default.removeItem(at: file)
        let empty = try await service.globalRecords()
        XCTAssertTrue(empty.isEmpty)
        try Data("""
        {"version":2,"servers":[{"name":"old","transport":"stdio","command":"/usr/bin/true",
          "args":[],"env":{},"headers":{},"isGloballyEnabled":true,"projectOverrides":{},
          "toolAccess":{"old_tool":"blocked"}}]}
        """.utf8).write(to: file)
        let records = await service.agentRecords(agentID: "codex", projectPath: project)
        let id = try XCTUnwrap(records.first?.stableID)
        try await service.setAgentEnabled(serverID: id, agentID: "codex", enabled: false)
        try await service.add(spec: spec("old", command: "/usr/bin/false"), scope: .user, projectPath: nil)
        try await service.setGlobalEnabled(name: "old", enabled: false)
        try await service.setGlobalEnabled(name: "old", enabled: true)
        service = MCPService(baseURL: root, claudeService: ClaudeService(cliStore: CLISessionStore(metaStore: SessionMetaStore())))
        let codex = await service.agentRecords(agentID: "codex", projectPath: project)
        let claude = await service.agentRecords(agentID: "claudeCode", projectPath: project)
        XCTAssertTrue(codex.isEmpty)
        XCTAssertEqual(claude.first?.stableID, id)
        try await service.setAgentEnabled(serverID: id, agentID: "codex", enabled: true)
        let reenabled = await service.agentRecords(agentID: "codex", projectPath: project)
        XCTAssertEqual(reenabled.first?.stableID, id)
    }

    func testMarketplaceInstallPersistsMetadataAndDefersCredentials() async throws {
        let data = Data("""
        {
          "slug": "catalog-server",
          "title": "Catalog Server",
          "description": "An MCP server",
          "category": "Developer Tools",
          "iconUrl": "/api/v1/mcp-marketplace/assets/icons/server.png",
          "screenshots": [],
          "transport": "http",
          "config": { "url": "https://example.com/mcp?tools=all", "defaultScope": "project" },
          "authType": "api_key",
          "authConfig": { "apiKey": { "placement": "query", "queryParam": "token" } }
        }
        """.utf8)
        let entry = try JSONDecoder().decode(MCPMarketplaceClient.Entry.self, from: data)
        let definition = try entry.record(client: MCPMarketplaceClient())
        try await service.installMarketplaceServer(definition, scope: .project, projectPath: project)

        let list = try await service.list(projectPath: project)
        let row = try XCTUnwrap(list.first { $0.name == entry.slug })
        XCTAssertEqual(row.marketplace?.iconURL?.host, "www.flowcy.dev")
        XCTAssertEqual(row.projectOverride, .enabled)
        XCTAssertFalse(row.isGloballyEnabled)
        XCTAssertEqual(row.endpoint, "https://example.com/mcp?tools=all")
        let probe = await service.probe(info: row)
        XCTAssertTrue(probe.requiresAuthentication)

        let connection = try definition.applyingMarketplaceCredentials(["query:token": "a+b&c"])
        let url = try XCTUnwrap(connection.url)
        let query = try XCTUnwrap(URLComponents(string: url)?.queryItems)
        XCTAssertEqual(query, [URLQueryItem(name: "tools", value: "all"), URLQueryItem(name: "token", value: "a+b&c")])
        XCTAssertEqual(URLComponents(string: url)?.percentEncodedQuery, "tools=all&token=a%2Bb%26c")

        do {
            try await service.installMarketplaceServer(definition, scope: .user, projectPath: nil)
            XCTFail("An install must preserve the existing configuration")
        } catch {
            let records = try await service.globalRecords()
            XCTAssertFalse(try XCTUnwrap(records.first { $0.name == entry.slug }).isGloballyEnabled)
        }
    }

    func testMentionContextResolvesWholeServerNames() {
        let names = ["git", "git tools", "issues.v2"]
        let context = AppState.mcpMentionContext(in: "@git tools check @issues.v2, then @git tools", names: names)
        XCTAssertTrue(context.hasSuffix("git tools, issues.v2."))
        XCTAssertEqual(AppState.mcpMentionContext(in: "dev@git @git/file @issues.v2.swift @unknown", names: names), "")
    }

    func testScopeKeepsOnlyTheAllowedServers() async throws {
        let records = await service.agentRecords(agentID: "claudeCode", projectPath: project)
        let healthy = try XCTUnwrap(records.first { $0.name == "healthy" }?.stableID)
        let scope = MCPService.ToolScope(agentID: "claudeCode", projectPath: project, servers: [healthy])
        let nothing = await service.routedTools(in: .init(agentID: "claudeCode", projectPath: project, servers: []))
        let something = await service.routedTools(in: scope)
        XCTAssertTrue(nothing.isEmpty)
        XCTAssertFalse(something.isEmpty)
        let found = try await service.lookupTools(MCPRouter.search, input: [:], scope: scope)
        XCTAssertFalse(String(describing: found).contains("broken"))
        for operation in [MCPRouter.search, MCPRouter.get] {
            do {
                _ = try await service.lookupTools(operation, input: ["server": "broken", "tool": "any"], scope: scope)
                XCTFail("\(operation) must not reach a server that isn't allowed")
            } catch is IDEToolError {}
        }
        do {
            _ = try await service.callRoutedTool(MCPRouter.use, arguments: ["server": "broken", "tool": "any", "arguments": .object([:])], in: scope) {
                XCTFail("The call must stop before it starts")
            }
            XCTFail("A server that isn't allowed can't be used")
        } catch is IDEToolError {}
    }

    func testProjectDisableAndProviderBridgeConfig() async throws {
        try await service.setProjectOverride(name: "broken", projectPath: project, override: .disabled)
        try await assertRoutedNames(["healthy"])
        let overrides = await service.codexConfigOverrides(projectPath: project, disableAllServers: true)
        XCTAssertTrue(overrides.isEmpty)
    }

    func testMigrationPreservesSingleOwnerAndNeverAssignsASharedGrant() async throws {
        let shared = URL(string: "https://oauth-fixture.example/shared")!
        let unique = URL(string: "https://oauth-fixture.example/single")!
        func legacy(_ url: URL) -> MCPOAuthService.Credential {
            .init(accessToken: "legacy", expiresAt: .distantFuture, clientID: "client",
                  tokenEndpoint: url.deletingLastPathComponent().appending(path: "token"), resource: url.absoluteString)
        }
        let memory = OAuthMemoryStorage([shared.absoluteString: legacy(shared), unique.absoluteString: legacy(unique)])
        let oauth = MCPOAuthService(storage: memory.storage)
        let config = MCPConfiguration(version: 1, servers: [
            .init(name: "personal", transport: .http, url: shared.absoluteString),
            .init(name: "team", transport: .sse, url: shared.absoluteString, isGloballyEnabled: false),
            .init(name: "single", transport: .http, url: unique.absoluteString)
        ])
        let file = root.appending(path: "mcp.json")
        try JSONEncoder().encode(config).write(to: file)
        service = MCPService(baseURL: root, claudeService: ClaudeService(cliStore: CLISessionStore(metaStore: SessionMetaStore())), oauth: oauth)
        // Removing a disabled alias as the first operation must not give its old grant to the survivor.
        try await service.remove(name: "team", scope: .user)
        let token = try await oauth.accessToken(for: .init(serverName: "single", resource: unique))
        XCTAssertEqual(token, "legacy")
        for name in ["personal", "team"] {
            let token = try await oauth.accessToken(for: .init(serverName: name, resource: shared))
            XCTAssertNil(token)
        }
        XCTAssertNil(try memory.storage.read(shared.absoluteString))
        XCTAssertNil(try memory.storage.read(unique.absoluteString))
        XCTAssertEqual(try JSONDecoder().decode(MCPConfiguration.self, from: Data(contentsOf: file)).version, 2)
    }

    func testHTTPProbeFailuresPreserveStatusAndAuthenticationRequirement() async throws {
        let url = try XCTUnwrap(URL(string: "https://mcp-probe.example/mcp"))
        for status in [202, 204, 401, 403, 404, 500] {
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            let failure = await service.httpFailure(response)
            if status < 300 {
                XCTAssertNil(failure)
            } else {
                XCTAssertEqual(failure?.ok, false)
                XCTAssertTrue(failure?.error?.contains("HTTP \(status)") == true)
                XCTAssertEqual(failure?.requiresAuthentication, status == 401)
            }
        }
        let challenged = try XCTUnwrap(HTTPURLResponse(
            url: url, statusCode: 403, httpVersion: nil,
            headerFields: ["WWW-Authenticate": "Bearer"]
        ))
        let failure = await service.httpFailure(challenged)
        XCTAssertEqual(failure?.requiresAuthentication, true)
    }

    private func spec(_ name: String, command: String = "/missing/mcp-routing-test-command") -> MCPServerSpec {
        MCPServerSpec(name: name, command: command)
    }

    func testCodexRetainsApprovalPolicyForBuiltInIDETools() async throws {
        try await service.add(spec: spec("rxcode-ide"), scope: .user, projectPath: nil)
        let overrides = await service.codexConfigOverrides(projectPath: project, bridgeCommand: bridge)
        let bridgeOverrides = overrides.filter { $0.hasPrefix("mcp_servers.rxcode-ide=") }
        XCTAssertEqual(bridgeOverrides.count, 1)
        let expected = Set(IDEToolRegistry.toolNamesWithoutApproval.map { "mcp_servers.rxcode-ide.tools.\($0).approval_mode=\"approve\"" })
        XCTAssertEqual(Set(overrides.filter { $0.hasSuffix(".approval_mode=\"approve\"") }), expected)
        let withoutBridge = await service.codexConfigOverrides(projectPath: project)
        XCTAssertFalse(withoutBridge.contains { $0.hasPrefix("mcp_servers.rxcode-ide") })
    }

    private func assertRoutedNames(_ names: [String], file: StaticString = #filePath, line: UInt = #line) async throws {
        let records = await service.agentRecords(agentID: "codex", projectPath: project)
        XCTAssertEqual(records.map(\.name).sorted(), names.sorted(), file: file, line: line)
        let mentions = await service.mentionNames(projectPath: project)
        XCTAssertEqual(mentions.sorted(), (names + ["rxcode-ide"]).sorted(), file: file, line: line)
        let acp = await service.acpMCPServers(projectPath: project, bridgeCommand: bridge)
        let acpNames = acp.compactMap { entry -> String? in
            guard case .string(let name) = entry["name"] else { return nil }
            return name
        }
        XCTAssertEqual(acpNames.sorted(), ["rxcode-ide"], file: file, line: line)
        let path = await service.writeClaudeConfig(projectPath: project, bridgeCommand: bridge)
        let data = try Data(contentsOf: URL(filePath: XCTUnwrap(path)))
        let config = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let servers = try XCTUnwrap(config["mcpServers"] as? [String: Any])
        XCTAssertEqual(servers.keys.sorted(), ["rxcode-ide"], file: file, line: line)
        let codex = await service.codexConfigOverrides(projectPath: project, bridgeCommand: bridge)
        XCTAssertEqual(codex.filter { $0.hasPrefix("mcp_servers.") && $0.contains("command=") }.count, 1)
    }
}

@MainActor
final class MCPOAuthBrowserTests: XCTestCase {
    func testDefaultBrowserPreferenceUsesProductHuntEndpointOnly() throws {
        func prefersDefaultBrowser(_ url: String) -> Bool {
            MCPOAuthBrowser.prefersDefaultBrowser(for: .init(
                name: "ProductHunt", transport: .http, endpoint: url, status: .unknown
            ))
        }
        XCTAssertTrue(prefersDefaultBrowser("https://mcp.producthunt.com/mcp"))
        XCTAssertFalse(prefersDefaultBrowser("https://mcp.producthunt.com.example.org/mcp"))
        XCTAssertFalse(prefersDefaultBrowser("https://mcp.producthunt.com/other"))
        XCTAssertFalse(prefersDefaultBrowser("https://example.org/mcp"))
    }

    func testFailureOpeningDefaultBrowserDoesNotWaitForCallback() async throws {
        let browser = MCPOAuthBrowser()
        let url = try XCTUnwrap(URL(string: "https://example.org/mcp"))
        do {
            _ = try await browser.authorizeWithLoopback(useDefaultBrowser: true, open: { _ in false }) { redirect in
                .init(url: url, state: "state", verifier: "verifier", clientID: "client", tokenEndpoint: url,
                      account: .init(serverName: "fixture", resource: url), redirectURI: redirect)
            }
            XCTFail("Expected a browser launch failure")
        } catch MCPOAuthService.AuthError.invalid(let message) {
            XCTAssertEqual(message, "Could not open the sign-in browser.")
        }
    }
}

// MARK: - Lazy router and catalog

@MainActor
final class MCPRouterTests: XCTestCase {
    private var root: URL!
    private var service: MCPService!
    private let scope = MCPService.ToolScope(agentID: "codex", projectPath: nil)

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        service = makeService()
        try fixture.write(to: root.appendingPathComponent("server.py"), atomically: true, encoding: .utf8)
        try await add("tracker")
    }

    override func tearDown() async throws {
        try FileManager.default.removeItem(at: root)
    }

    private func makeService() -> MCPService {
        MCPService(baseURL: root, claudeService: ClaudeService(cliStore: CLISessionStore(metaStore: SessionMetaStore())))
    }

    private func add(_ name: String) async throws {
        try await service.add(spec: .init(name: name, command: "/usr/bin/python3",
                                         args: [root.appendingPathComponent("server.py").path, name]),
                              scope: .user, projectPath: nil)
    }

    private func starts(_ name: String = "tracker") -> Int {
        (try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8).count) ?? 0
    }

    private func waitForStart() async throws {
        for _ in 0..<200 {
            if starts() > 0 { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Fixture did not start")
    }

    func testSessionApprovalCoversOnlyOneServerAndTool() async {
        let server = PermissionServer()
        let (_, events) = await server.subscribe()
        let cases = [("one", "tracker", "find"), ("two", "tracker", "find"),
                     ("three", "tracker", "publish"), ("four", "calendar", "find")]
        let pending = cases.map { id, target, operation in
            Task {
                await server.requestDecision(toolUseId: id, sessionId: "test", toolName: MCPRouter.use,
                    toolInput: ["server": .string(target), "tool": .string(operation), "arguments": .object([:])],
                    mode: .default)
            }
        }
        var requests = events.makeAsyncIterator()
        for _ in cases { _ = await requests.next() }
        let covered = await server.respond(toolUseId: "one", decision: .allowSessionTool)
        XCTAssertEqual(covered, ["two"])
        _ = await server.cancelPending(sessionId: "test")
        for (index, task) in pending.enumerated() {
            let outcome = await task.value
            XCTAssertEqual(outcome, index < 2 ? .allow : .deny)
        }
    }

    func testColdStartupAndLookupApprovals() async throws {
        let names = await service.routedTools(in: scope).map(\.name)
        XCTAssertEqual(names, ["mcp_search_tools", "mcp_get_tool", "mcp_use_tool"])
        XCTAssertEqual(starts(), 0)
        for name in names {
            let qualified = IDEToolRegistry.mcpToolPrefix + name
            XCTAssertEqual(IDEToolRegistry.skipsApproval(forQualifiedName: qualified), name != MCPRouter.use)
            XCTAssertEqual(ACPService.isIDEPermissionExempt(["title": .string(qualified)]), name != MCPRouter.use)
        }
        let result = try await service.lookupTools(MCPRouter.search, input: [:], scope: scope)
        XCTAssertEqual(result["pending"], ["tracker"])
        let list = try await service.lookupTools(MCPRouter.search, input: ["server": "tracker"], scope: scope)
        XCTAssertEqual(list["tools"]?.arrayValue?.count, 20)
        XCTAssertEqual(list["next_offset"], 20)
        XCTAssertFalse(list.prettyJSONString.contains("inputSchema"))
        let next = try await service.lookupTools(MCPRouter.search, input: ["offset": 20], scope: scope)
        XCTAssertEqual(next["tools"]?.arrayValue?.count, 5)
        XCTAssertEqual(starts(), 1)
    }

    func testSharedCacheRestartForceRefreshAndFailure() async throws {
        let infos = try await service.list(projectPath: nil)
        let info = try XCTUnwrap(infos.first)
        let mcp = try XCTUnwrap(service)
        async let refresh = mcp.settingsCatalog(info, request: .force)
        try await waitForStart()
        let get = try await mcp.lookupTools(MCPRouter.get, input: ["server": "tracker", "tool": "find_0"], scope: scope)
        XCTAssertEqual(get["descriptor"]?["inputSchema"]?["type"], "object")
        let first = await refresh
        XCTAssertEqual(first?.probe.tools.count, 25)
        XCTAssertEqual(starts(), 1)
        let due = try XCTUnwrap(first?.nextRefresh)
        XCTAssertTrue((3600...7200).contains(due.timeIntervalSinceNow))
        let restarted = makeService()
        let saved = await restarted.settingsCatalog(info, request: .scheduled)
        XCTAssertEqual(saved?.probe.tools.count, 25)
        XCTAssertEqual(starts(), 1)
        try Data().write(to: root.appendingPathComponent("offline"))
        let failed = await restarted.settingsCatalog(info, request: .force)
        XCTAssertEqual(failed?.probe.ok, false)
        XCTAssertEqual(failed?.stale, true)
        XCTAssertEqual(failed?.probe.tools.count, 25)
        _ = await restarted.settingsCatalog(info, request: .scheduled)
        XCTAssertEqual(starts(), 2)
        try FileManager.default.removeItem(at: root.appendingPathComponent("offline"))
        try Data().write(to: root.appendingPathComponent("changed"))
        let fresh = await restarted.settingsCatalog(info, request: .force)
        XCTAssertEqual(fresh?.probe.tools.count, 1)
        XCTAssertEqual(fresh?.stale, false)
        XCTAssertEqual(starts(), 3)
    }

    func testRevocationDuringDiscoveryCannotRepopulateCatalog() async throws {
        let mcp = try XCTUnwrap(service)
        let infos = try await mcp.list(projectPath: nil)
        let info = try XCTUnwrap(infos.first)
        async let refresh = mcp.settingsCatalog(info, request: .force)
        try await waitForStart()
        try await mcp.setGlobalEnabled(name: info.name, enabled: false)
        let discarded = await refresh
        XCTAssertNil(discarded)
        let offered = await mcp.routedTools(in: scope)
        XCTAssertTrue(offered.isEmpty)
        let result = try await mcp.lookupTools(MCPRouter.search, input: [:], scope: scope)
        XCTAssertEqual(result["tools"], [])
    }

    func testLiveValidationAndSingleInvocation() async throws {
        for tool in ["hidden", "find_0"] {
            do {
                _ = try await service.callRoutedTool(MCPRouter.use,
                    arguments: ["server": "tracker", "tool": .string(tool), "arguments": .object([:])],
                    in: scope, validateScope: {})
                XCTFail("Invalid or hidden call succeeded")
            } catch {}
        }
        XCTAssertEqual(starts("calls"), 0)
        let value = try await service.callRoutedTool(MCPRouter.use,
            arguments: ["server": "tracker", "tool": "find_0", "arguments": ["key": "ABC"]],
            in: scope, validateScope: {})
        XCTAssertEqual(value["content"]?[0]?["text"], "ok")
        XCTAssertEqual(starts("calls"), 1)
    }

    func testIndependentProjectsAndBoundedQueue() async throws {
        try await add("second")
        try await add("third")
        _ = try await service.lookupTools(MCPRouter.search, input: [:], scope: scope)
        let catalog = await service.catalog
        XCTAssertEqual(catalog.running, 2)
        XCTAssertEqual(catalog.pending.count, 1)
        for server in ["third", "tracker", "second"] {
            _ = try await service.lookupTools(MCPRouter.search, input: ["server": .string(server)], scope: scope)
            XCTAssertEqual(starts(server), 1)
        }
        let project = MCPService.ToolScope(agentID: "codex", projectPath: root.path)
        _ = try await service.lookupTools(MCPRouter.search, input: ["server": "tracker"], scope: project)
        XCTAssertEqual(starts(), 2)
    }

    func testOpeningServerDisplaysCacheAndForcesOnlyThatServer() async throws {
        try await add("calendar")
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        state.mcp = service
        await state.refreshMCPServers()
        let info = try XCTUnwrap(state.mcpServers.first { $0.name == "tracker" })
        await state.probeMCPServer(info: info)
        XCTAssertEqual(state.mcpProbeResults[info.id]?.tools.count, 25)
        try Data().write(to: root.appendingPathComponent("changed"))
        let rootView = MCPSettingsTab().environment(state).frame(width: 820, height: 410)
        let window = NSWindow(contentViewController: NSHostingController(rootView: rootView))
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXRoleAttribute as CFString, &role)
        try await Task.sleep(for: .milliseconds(350))
        try capture(window, "MCP servers")
        var elements: [AnyObject] = [window]
        while let item = elements.popLast() {
            if item.accessibilityLabel?() == "View details for tracker" {
                XCTAssertEqual(item.accessibilityPerformPress?(), true)
                break
            }
            if let children = item.accessibilityChildren?() { elements += children.map { $0 as AnyObject } }
        }
        let deadline = ContinuousClock.now + .seconds(6)
        while starts() < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(state.mcpProbeResults[info.id]?.tools.count, 25)
        while state.mcpInFlightProbes.contains(info.id), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(starts(), 2)
        XCTAssertEqual(starts("calendar"), 0)
        XCTAssertEqual(state.mcpProbeResults[info.id]?.tools.count, 1)
        try await Task.sleep(for: .milliseconds(250))
        try capture(XCTUnwrap(window.attachedSheet), "MCP server details")
    }

    private func capture(_ window: NSWindow, _ name: String) throws {
        let view = try XCTUnwrap(window.contentView)
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        // Hosting views are transparent. Capture them against the native window surface.
        let surface = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: surface))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.windowBackgroundColor.setFill()
            view.bounds.fill()
            _ = bitmap.draw(in: view.bounds, from: NSRect(origin: .zero, size: bitmap.size),
                            operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
        }
        NSGraphicsContext.restoreGraphicsState()
        XCTAssertEqual(surface.colorAt(x: 1, y: 1)?.alphaComponent, 1)
        let png = try XCTUnwrap(surface.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private var fixture: String {
        #"""
        import sys, json, pathlib, time
        root = pathlib.Path(__file__).parent
        def mark(name):
            with (root / name).open('a') as f:
                f.write('x')
        mark(sys.argv[1])
        if (root / 'offline').exists():
            sys.exit(1)
        for line in sys.stdin:
            req = json.loads(line)
            if 'id' not in req:
                continue
            result = {}
            if req['method'] == 'initialize':
                result = {'serverInfo':{'name':'Issue Tracker','version':'1.0'}}
            if req['method'] == 'tools/list':
                time.sleep(.35)
                count = 1 if (root / 'changed').exists() else 25
                schema = {'type':'object', 'properties':{'key':{'type':'string'}}, 'required':['key']}
                tools = [{'name': 'find_issue' if count == 1 else 'find_' + str(i), 'inputSchema':schema} for i in range(count)]
                tools.append({'name':'hidden','inputSchema':{'type':'object'},'_meta':{'ui':{'visibility':['app']}}})
                result = {'tools':tools}
            elif req['method'] == 'tools/call':
                mark('calls')
                result = {'content':[{'type':'text','text':'ok'}]}
            print(json.dumps({'jsonrpc':'2.0','id':req['id'],'result':result}), flush=True)
        """#
    }
}
