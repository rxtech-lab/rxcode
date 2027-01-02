import AgentManagementUI
import Foundation
import RxAgentClients
import RuntimeProtocol
import RxAgentCore
import RxCodeCore
import XCTest
@testable import RxCode

@MainActor
final class ComposerAccountSectionTests: XCTestCase {
    func testInstallationDoesNotImplyLoginCheckFinished() {
        let display = ComposerAccountSection.display
        XCTAssertEqual(display(.notInstalled, false, true, false), .wait)
        XCTAssertEqual(display(.authRequired, false, true, false), .wait)
        XCTAssertEqual(display(.ready, false, true, false), .show)
        XCTAssertEqual(display(.notInstalled, true, false, false), .show)
    }

    func testRecheckInterruptedOrCachedLoginBeforeShowingSignIn() {
        for loaded in [false, true] {
            XCTAssertEqual(ComposerAccountSection.display(
                for: .authRequired, loaded: loaded, refreshing: false, checked: false
            ), .recheck)
        }
        XCTAssertEqual(ComposerAccountSection.display(
            for: .authRequired, loaded: true, refreshing: true, checked: true
        ), .wait)
        XCTAssertEqual(ComposerAccountSection.display(
            for: .authRequired, loaded: true, refreshing: false, checked: true
        ), .show)
    }

    func testAccountActionsRemainAvailableDuringDiscovery() {
        for state in [AgentClientReadiness.State.ready, .authenticating, .authExpired, .disabled, .incompleteConfiguration] {
            XCTAssertEqual(ComposerAccountSection.display(
                for: state, loaded: true, refreshing: true, checked: false
            ), .show)
        }
    }
}

final class SDKExecutionMigrationTests: XCTestCase {
    @MainActor
    func testProvidersUseSDKBackends() {
        let state = AppState(startBackgroundServices: false)
        for provider in [RxCodeCore.AgentProvider.claudeCode, .codex, .acp, .flowcy] {
            let backend = state.backend(for: provider)
            XCTAssertTrue(backend is SDKAgentBackend)
            XCTAssertEqual(backend.supportsSteering, provider == .claudeCode || provider == .codex)
        }
    }

    @MainActor
    func testACPBackendNeverFallsBackToFirstEnabledClientWhenSpecMissingOrDisabled() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("acp-nofallback-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = ACPClientStore(file: dir.appendingPathComponent("clients.json"), service: "test.acp.\(UUID().uuidString)")
        let profile = ACPClientProfile(
            installation: ACPInstallation(
                id: "other-enabled",
                registryID: "opencode",
                version: "1.0.0",
                name: "Other Enabled",
                launch: .custom(command: "/bin/sh", args: ["-c", "exit 0"])
            ),
            enabled: true
        )
        try store.save([profile], replacing: [])
        let manager = AgentClientManager(store: store)
        let backends = SDKBackendFactory.makeBackends(
            permissionServer: PermissionServer(),
            manager: manager,
            claudeBinary: { nil },
            codexBinary: { nil }
        )
        let acpBackend = try XCTUnwrap(backends[.acp])

        // 1. Missing acpSpec must fail cleanly and NOT redirect to `other-enabled`.
        let missingStreamID = UUID()
        let missingReq = BackendSendRequest(
            streamId: missingStreamID,
            prompt: "hello",
            cwd: dir.path,
            sessionId: "existing-sess",
            model: nil,
            effort: nil,
            permissionMode: .default,
            planMode: false,
            acpSpec: nil,
            clientSessionKey: "thread-1"
        )
        var missingResult: ResultEvent?
        for await event in await acpBackend.send(missingReq) {
            if case .result(let r) = event { missingResult = r }
        }
        XCTAssertEqual(missingResult?.isError, true)
        let missingErr = await acpBackend.consumeStderr(for: missingStreamID)
        XCTAssertTrue(missingErr?.contains("missing or disabled") == true)
        await acpBackend.finalize(streamId: missingStreamID)

        // 2. Disabled acpSpec must also fail cleanly without falling back.
        let disabledStreamID = UUID()
        let disabledSpec = ACPClientSpec(
            id: "disabled-client",
            displayName: "Disabled",
            enabled: false,
            launch: .custom(command: "/bin/sh", args: [], env: [:])
        )
        let disabledReq = BackendSendRequest(
            streamId: disabledStreamID,
            prompt: "hello",
            cwd: dir.path,
            sessionId: "existing-sess",
            model: nil,
            effort: nil,
            permissionMode: .default,
            planMode: false,
            acpSpec: disabledSpec,
            clientSessionKey: "thread-2"
        )
        var disabledResult: ResultEvent?
        for await event in await acpBackend.send(disabledReq) {
            if case .result(let r) = event { disabledResult = r }
        }
        XCTAssertEqual(disabledResult?.isError, true)
        await acpBackend.finalize(streamId: disabledStreamID)
    }

    func testStartupCancellationPreventsDelayedPromptSubmission() async throws {
        actor SpyClient: RxAgentCore.AgentClient {
            let id: AgentClientID = .claudeCode
            let displayName = "Spy"
            let provider: RxAgentCore.AgentProvider = .claudeCode
            let capabilities: AgentCapabilities = .init()
            var sendCount = 0

            func isAvailable() async -> Bool { true }
            nonisolated func send(_ request: AgentSendRequest) -> AsyncStream<AgentEvent> {
                AsyncStream { continuation in
                    Task {
                        await self.increment()
                        continuation.yield(.turnEnded(TurnResult(isError: false, durationMS: 1, nativeSessionID: "s1")))
                        continuation.finish()
                    }
                }
            }
            private func increment() { sendCount += 1 }
            func cancel(turn: UUID) async {}
        }

        let spy = SpyClient()
        let backend = SDKAgentBackend(
            provider: .claudeCode,
            capabilities: RxCodeCore.AgentProvider.claudeCode.staticCapabilities,
            permissionServer: PermissionServer(),
            resolveClient: { _ in
                try? await Task.sleep(for: .milliseconds(150))
                return .init(spy)
            }
        )

        let streamID = UUID()
        let req = BackendSendRequest(
            streamId: streamID,
            prompt: "should not submit",
            cwd: FileManager.default.temporaryDirectory.path,
            sessionId: nil,
            model: nil,
            effort: nil,
            permissionMode: .default,
            planMode: false,
            clientSessionKey: "cancel-startup"
        )
        let stream = backend.send(req)
        await backend.cancel(streamId: streamID)
        var result: ResultEvent?
        for await event in stream {
            if case .result(let r) = event { result = r }
        }
        await backend.finalize(streamId: streamID)

        let count = await spy.sendCount
        XCTAssertEqual(count, 0, "Cancelled startup must never submit a delayed prompt.")
        XCTAssertEqual(result?.isError, false)
    }

    func testCodexReleasesThreadBeforeResultOrCancellationReturns() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let binary = dir.appendingPathComponent("client")
        let script = """
        #!/usr/bin/python3
        import fcntl, json, pathlib, signal, sys, time
        writer = pathlib.Path(__file__).with_name("writer").open("w")
        signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGINT, signal.SIGTERM})
        def close(signum, frame):
            time.sleep(0.15)
            sys.exit(0)
        signal.signal(signal.SIGTERM, close)
        signal.signal(signal.SIGINT, close)
        for line in sys.stdin:
            req = json.loads(line)
            if "id" not in req:
                continue
            method = req["method"]
            result = {}
            if method in ("thread/start", "thread/resume"):
                fcntl.lockf(writer, fcntl.LOCK_EX | fcntl.LOCK_NB)
                result = {"thread":{"id":"session"}}
            print(json.dumps({"jsonrpc":"2.0", "id":req["id"], "result":result}), flush=True)
            if method == "turn/start" and not pathlib.Path(__file__).with_name("hold").exists():
                print(json.dumps({"method":"turn/completed", "params":{"turn":{"status":"completed"}}}), flush=True)
        time.sleep(0.3)
        """
        try script.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let backend: any AgentBackend = SDKAgentBackend(
            provider: .codex, capabilities: RxCodeCore.AgentProvider.codex.staticCapabilities,
            permissionServer: PermissionServer(), resolveClient: { _ in .init(CodexClient(binaryPath: binary.path)) }
        )
        let writer = dir.appendingPathComponent("writer")
        // Check the actual process lock even if the SDK had to force the child to exit.
        func hasWriter() throws -> Bool {
            let file = try FileHandle(forUpdating: writer)
            defer { try? file.close() }
            return lockf(file.fileDescriptor, F_TEST, 0) != 0
        }
        for cancel in [false, true] {
            if cancel { try Data().write(to: dir.appendingPathComponent("hold")) }
            let request = BackendSendRequest(streamId: UUID(), prompt: "design", cwd: dir.path,
                                             sessionId: cancel ? "session" : nil, model: nil,
                                             permissionMode: .default, isEphemeral: true, clientSessionKey: "design")
            var checked = false
            for await event in await backend.send(request) {
                if cancel, case .system(let system) = event, system.subtype == "init" {
                    XCTAssertTrue(try hasWriter())
                    await backend.cancel(streamId: request.streamId)
                } else if !cancel, case .result(let result) = event {
                    XCTAssertFalse(result.isError)
                    XCTAssertEqual(result.sessionId, "session")
                } else {
                    continue
                }
                XCTAssertFalse(try hasWriter(), "The next design turn can resume immediately")
                checked = true
                break
            }
            await backend.finalize(streamId: request.streamId)
            XCTAssertTrue(checked)
        }
    }

    func testCodexWriterConflictShowsRecoveryMessage() async throws {
        let client = HTTPAgentClient(id: .codex, displayName: "Codex") { _, output in
            output.yield(.failed(.processExited(code: -1, stderr:
                "[31mERROR[0m thread-store conflict: thread session already has an active writer")))
            output.finish()
        }
        let backend = SDKAgentBackend(
            provider: .codex, capabilities: RxCodeCore.AgentProvider.codex.staticCapabilities,
            permissionServer: PermissionServer(), resolveClient: { _ in .init(client) }
        )
        let request = BackendSendRequest(streamId: UUID(), prompt: "retry", cwd: "/", sessionId: "session",
                                         model: nil, permissionMode: .default, isEphemeral: true, clientSessionKey: "design")
        var failed = false
        for await event in backend.send(request) {
            if case .result(let result) = event { failed = result.isError }
        }
        XCTAssertTrue(failed)
        await backend.finalize(streamId: request.streamId)
        let detail = await backend.consumeStderr(for: request.streamId)
        XCTAssertEqual(detail, "Codex is still writing to this thread. Wait for the other turn to finish, then retry.")
    }

    func testCodexSDKForwardsOnlyApprovedNativeWindows() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("codex")
        let script = """
        #!/usr/bin/python3
        import json, sys
        def send(obj):
            print(json.dumps(obj), flush=True)
        for line in sys.stdin:
            req = json.loads(line)
            if 'id' not in req:
                continue
            method = req.get('method')
            if method == 'thread/start':
                send({'id': req['id'], 'result': {'thread': {'id': 'test-thread'}}})
            elif method == 'turn/start':
                send({'id': req['id'], 'result': {'status': 'inProgress'}})
                send({'id': 123, 'method': 'mcpServer/elicitation/request', 'params': {
                    'serverName': 'cua_repl', 'elicitationId': 'approval', '_meta': {'tool_name': 'js'}}})
            elif req['id'] == 123:
                item = {'type': 'mcpToolCall', 'server': 'cua_repl', 'tool': 'js', 'id': 'call',
                        'pluginId': 'unified-computer-use@openai-bundled', 'arguments': {'title': 'Inspecting Xcode'}}
                send({'method': 'item/started', 'params': {'item': item}})
                surface = {'kind': 'computerUse', 'app': {'kind': 'appId', 'appId': 'com.apple.dt.Xcode'}}
                item.update(status='completed', result={'content': [], '_meta': {'codex/toolSurface': surface}})
                send({'method': 'item/completed', 'params': {'item': item}})
                send({'method': 'turn/completed', 'params': {'turn': {'status': 'completed'}}})
            else:
                send({'id': req['id'], 'result': {}})
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        for approved in [false, true] {
            let server = PermissionServer()
            let (_, prompts) = await server.subscribe()
            let responder = Task {
                for await prompt in prompts {
                    await server.respond(toolUseId: prompt.id, decision: approved ? .allowSessionTool : .deny)
                    break
                }
            }
            defer { responder.cancel() }
            let backend = SDKAgentBackend(provider: .codex, capabilities: RxCodeCore.AgentProvider.codex.staticCapabilities,
                                          permissionServer: server, resolveClient: { _ in .init(CodexClient(binaryPath: executable.path)) })
            let request = BackendSendRequest(streamId: UUID(), prompt: "test", cwd: directory.path, sessionId: nil,
                                             model: nil, permissionMode: .default, clientSessionKey: "test")
            var previews: [ComputerUseMonitorWindow] = []
            var completed = false
            for await event in backend.send(request) {
                if case .computerUseWindows(let windows) = event { previews += windows }
                if case .result(let result) = event { completed = !result.isError }
            }
            await backend.finalize(streamId: request.streamId)
            XCTAssertTrue(completed)
            XCTAssertEqual(previews.map(\.id), approved ? [.native(appID: "com.apple.dt.Xcode")] : [])
        }
    }

    func testCodexSDKBackendEnforcesMCPVerificationBeforeSubmittingTurn() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sdk-codex-mcp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func runCase(mode: String) async throws -> (turns: Int, isError: Bool) {
            let scriptURL = dir.appendingPathComponent("codex-\(mode).py")
            let turnsFile = dir.appendingPathComponent("turns-\(mode).txt")
            let script = """
            #!/usr/bin/python3
            import json, sys
            mode = \(String(reflecting: mode))
            turns_file = \(String(reflecting: turnsFile.path))
            polls = 0
            for line in sys.stdin:
                req = json.loads(line)
                if 'id' not in req:
                    continue
                m = req['method']
                res = {}
                if m == 'config/read':
                    res = {'config': {'mcp_servers': {'rxcode-ide': {'command': '/usr/bin/true', 'enabled': True}}}}
                elif m == 'thread/start':
                    res = {'thread': {'id': 'codex-thread-1'}}
                elif m == 'mcpServerStatus/list':
                    polls += 1
                    if mode == 'healthy':
                        res = {'data': [{'name': 'rxcode-ide', 'runtimeStatus': 'connected'}]}
                    elif mode == 'poll':
                        status = 'starting' if polls == 1 else 'connected'
                        res = {'data': [{'name': 'rxcode-ide', 'runtimeStatus': status}]}
                    elif mode == 'unexpected_later_page':
                        if req.get('params', {}).get('cursor') == 'p2':
                            res = {'data': [{'name': 'rogue', 'runtimeStatus': 'connected'}]}
                        else:
                            res = {'data': [{'name': 'rxcode-ide', 'runtimeStatus': 'connected'}], 'nextCursor': 'p2'}
                    elif mode == 'repeated_cursor':
                        res = {'data': [{'name': 'rxcode-ide', 'runtimeStatus': 'connected'}], 'nextCursor': 'same'}
                    elif mode == 'missing_bridge':
                        res = {'data': []}
                elif m == 'turn/start':
                    with open(turns_file, 'a') as f:
                        f.write('1\\n')
                    print(json.dumps({'id': req['id'], 'result': {'status': 'inProgress'}}), flush=True)
                    print(json.dumps({'method': 'item/agentMessage/delta', 'params': {'delta': 'ok'}}), flush=True)
                    print(json.dumps({'method': 'turn/completed', 'params': {'turn': {'status': 'completed'}}}), flush=True)
                    continue
                print(json.dumps({'id': req['id'], 'result': res}), flush=True)
            """
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

            let backend = SDKAgentBackend(
                provider: .codex,
                capabilities: RxCodeCore.AgentProvider.codex.staticCapabilities,
                permissionServer: PermissionServer(),
                resolveClient: { _ in
                    .init(CodexClient(
                        binaryPath: scriptURL.path,
                        mcpVerification: CodexMCPVerificationPolicy(
                            requiredBridgeName: "rxcode-ide",
                            retryDelay: .milliseconds(10),
                            maxRetries: 3
                        )
                    ))
                }
            )

            let streamID = UUID()
            let req = BackendSendRequest(
                streamId: streamID,
                prompt: "verify mcp",
                cwd: dir.path,
                sessionId: nil,
                model: nil,
                effort: nil,
                permissionMode: .default,
                planMode: false,
                clientSessionKey: "codex-\(mode)",
                ideBridgeCommand: MCPBridgeCommand(command: "/usr/bin/true", args: [])
            )
            var isError = false
            for await event in backend.send(req) {
                if case .result(let r) = event { isError = r.isError }
            }
            await backend.finalize(streamId: streamID)
            let count = (try? String(contentsOf: turnsFile, encoding: .utf8))?
                .split(separator: "\n").count ?? 0
            return (count, isError)
        }

        let healthy = try await runCase(mode: "healthy")
        XCTAssertEqual(healthy.turns, 1)
        XCTAssertFalse(healthy.isError)

        let polled = try await runCase(mode: "poll")
        XCTAssertEqual(polled.turns, 1)
        XCTAssertFalse(polled.isError)

        let laterPage = try await runCase(mode: "unexpected_later_page")
        XCTAssertEqual(laterPage.turns, 0)
        XCTAssertTrue(laterPage.isError)

        let repeated = try await runCase(mode: "repeated_cursor")
        XCTAssertEqual(repeated.turns, 0)
        XCTAssertTrue(repeated.isError)

        let missing = try await runCase(mode: "missing_bridge")
        XCTAssertEqual(missing.turns, 0)
        XCTAssertTrue(missing.isError)
    }
}

@MainActor
final class ClientMCPTests: XCTestCase {
    func testClientConfigurationSurvivesNewAndResumedChats() async throws {
        for provider in [RxCodeCore.AgentProvider.codex, .claudeCode, .acp] {
            for resume in [false, true] {
                let trace = try await launch(provider, resume: resume)
                let args = try XCTUnwrap(trace["args"]?.arrayValue?.compactMap(\.stringValue))
                XCTAssertFalse(trace.rawJSONString.contains("settings-only"))
                switch provider {
                case .codex:
                    XCTAssertEqual(trace["method"]?.stringValue, resume ? "thread/resume" : "thread/start")
                    XCTAssertEqual(trace["rustLog"]?.stringValue,
                                   ProcessInfo.processInfo.environment["RUST_LOG"] ?? "error,rmcp::transport::worker=off")
                    XCTAssertNil(trace["params"]?["config"]?["mcp_servers"])
                    XCTAssertNil(trace["params"]?["config"]?["plugins"])
                    XCTAssertTrue(args.contains("mcp_servers.rxcode-ide.required=true"))
                    XCTAssertEqual(args.filter { $0.hasPrefix("mcp_servers.rxcode-ide=") }.count, 1)
                    XCTAssertFalse(args.contains { $0.hasPrefix("mcp_servers=") || $0.hasPrefix("plugins=")
                        || $0 == "features.apps=false" || $0 == "features.remote_plugin=false" })
                case .claudeCode:
                    XCTAssertFalse(args.contains("--strict-mcp-config"))
                    XCTAssertEqual(args.contains("--resume"), resume)
                    let index = try XCTUnwrap(args.firstIndex(of: "--mcp-config"))
                    let config = try RxCodeCore.JSONValue(jsonData: Data(XCTUnwrap(args.dropFirst(index + 1).first).utf8))
                    XCTAssertEqual(config["mcpServers"]?.objectValue?.keys.sorted(), ["rxcode-ide"])
                case .acp:
                    XCTAssertEqual(trace["method"]?.stringValue, resume ? "session/load" : "session/new")
                    XCTAssertEqual(trace["params"]?["mcpServers"]?.arrayValue?.compactMap { $0["name"]?.stringValue }, ["rxcode-ide"])
                    XCTAssertTrue(args.contains("--client-settings"))
                default: XCTFail("Unexpected provider")
                }
            }
        }
    }

    func testOmittingIDEBridgeDoesNotDisableClientMCP() async throws {
        for provider in [RxCodeCore.AgentProvider.codex, .claudeCode, .acp] {
            let trace = try await launch(provider, resume: false, hasBridge: false)
            XCTAssertFalse(trace.rawJSONString.contains("rxcode-ide"))
            XCTAssertFalse(trace.rawJSONString.contains("settings-only"))
            let args = try XCTUnwrap(trace["args"]?.arrayValue?.compactMap(\.stringValue))
            XCTAssertFalse(args.contains("--strict-mcp-config"))
            XCTAssertFalse(args.contains("features.apps=false"))
            XCTAssertFalse(args.contains("features.remote_plugin=false"))
        }
    }

    func testCodexDesignTurnsUseReadOnlySandboxWithoutPlanInstructions() async throws {
        for resume in [false, true] {
            let trace = try await launch(.codex, resume: resume, hasBridge: false, ephemeral: true)
            XCTAssertEqual(trace["params"]?["sandbox"]?.stringValue, "read-only")
            XCTAssertTrue((trace["params"]?["developerInstructions"]?.stringValue ?? "").isEmpty)
        }
    }

    func testCodexArtworkReviewSubmitsImageWithoutRequiringIDEBridge() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let binary = try makeClientFixture(in: dir)
        let client = try await CodexAppServer(executableURL: binary).makeToolFreeClient()
        let image = Data("approved portrait".utf8)
        let request = AgentSendRequest(
            threadID: AgentThreadID(), prompt: "Review the portrait.",
            attachments: [.init(kind: .image(image, mimeType: "image/jpeg"))],
            workingDirectory: dir, allowedTools: []
        )
        var completed = false
        for await event in client.send(request) {
            if case .failed(let error) = event { XCTFail(error.description) }
            if case .turnEnded(let result) = event { completed = !result.isError }
        }
        XCTAssertTrue(completed)
        let trace = try RxCodeCore.JSONValue(jsonData: Data(contentsOf: dir.appendingPathComponent("trace")))
        let args = try XCTUnwrap(trace["args"]?.arrayValue?.compactMap(\.stringValue))
        XCTAssertFalse(args.contains { $0.contains("rxcode-ide") })
        XCTAssertEqual(trace["params"]?["sandbox"]?.stringValue, "read-only")
        XCTAssertEqual(trace["params"]?["config"]?["mcp_servers"]?["other"]?["enabled"]?.boolValue, false)
        let turn = try RxCodeCore.JSONValue(jsonData: Data(contentsOf: dir.appendingPathComponent("turn")))
        XCTAssertEqual(turn["sandboxPolicy"]?["type"]?.stringValue, "readOnly")
        XCTAssertEqual(turn["input"]?[1]?["url"]?.stringValue, "data:image/jpeg;base64,\(image.base64EncodedString())")
    }

    func testRestrictedTurnsKeepTheirDedicatedToolSurface() {
        XCTAssertTrue(BackendToolPolicy(role: .mainAgent).isolatesClientMCP)
        XCTAssertTrue(BackendToolPolicy(role: .helper, isGroupTurn: true).isolatesClientMCP)
        XCTAssertFalse(BackendToolPolicy(role: .helper).isolatesClientMCP)
        let request = BackendSendRequest(streamId: UUID(), prompt: "plan", cwd: "/", sessionId: nil, model: nil,
                                         permissionMode: .plan, isEphemeral: true, clientSessionKey: "planning",
                                         ideBridgeCommand: .init(command: "/usr/bin/true", args: []))
        XCTAssertTrue(request.isolatesClientMCP)
        XCTAssertEqual(request.sdkMCPServers(for: .claudeCode).map(\.name), ["rxcode-ide"])
    }

    func testChatOnlyTurnsStartWithoutCommandsOrFiles() async throws {
        let policy = BackendToolPolicy(role: .mainAgent, chatOnly: true)
        for hasBridge in [true, false] {
            let claude = try await launch(.claudeCode, resume: false, hasBridge: hasBridge, policy: policy)
            let args = try XCTUnwrap(claude["args"]?.arrayValue?.compactMap(\.stringValue))
            XCTAssertTrue(args.contains("--tools="))
            XCTAssertTrue(args.contains("--strict-mcp-config"))
            XCTAssertFalse(args.contains { $0.contains("settings-only") })
            XCTAssertEqual(claude["noPersonalNotes"]?.stringValue, "1")
        }
        let codex = try await launch(.codex, resume: false, policy: policy)
        let args = try XCTUnwrap(codex["args"]?.arrayValue?.compactMap(\.stringValue))
        XCTAssertEqual(codex["params"]?["sandbox"]?.stringValue, "read-only")
        XCTAssertEqual(codex["params"]?["config"]?["mcp_servers"]?["other"]?["enabled"]?.boolValue, false)
        for override in ChatOnly.codexOverrides { XCTAssertTrue(args.contains(override), override) }
        let normal = try await launch(.claudeCode, resume: false)
        XCTAssertFalse(try XCTUnwrap(normal["args"]?.arrayValue).contains("--tools="))
    }

    private func makeClientFixture(in dir: URL) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let binary = dir.appendingPathComponent("client")
        let script = """
        #!/usr/bin/python3
        import json, os, pathlib, sys
        def send(data):
            print(json.dumps(data), flush=True)
        def record(req):
            pathlib.Path(__file__).with_name("trace").write_text(json.dumps(dict(req, args=sys.argv[1:], rustLog=os.getenv("RUST_LOG"), noPersonalNotes=os.getenv("CLAUDE_CODE_DISABLE_CLAUDE_MDS"))))
        bridge = {"rxcode-ide":{"command":"/usr/bin/true"}} if any("rxcode-ide" in arg for arg in sys.argv) else {}
        for line in sys.stdin:
            req = json.loads(line)
            if req.get("type") == "user":
                record({})
                send({"type":"result", "subtype":"success", "session_id":"session", "is_error":False})
                break
            if "id" not in req:
                continue
            method = req["method"]
            result = {}
            if method == "initialize":
                result = {"protocolVersion":1, "agentCapabilities":{"loadSession":True}}
            elif method == "config/read":
                result = {"config":{"mcp_servers":{"other":{"command":"/usr/bin/false","enabled":True}, **bridge}}}
            elif method == "mcpServerStatus/list":
                result = {"data":[{"name":name, "runtimeStatus":"connected"} for name in bridge]}
            elif method in ("thread/start", "thread/resume", "session/new", "session/load"):
                record(req)
                result = {"thread":{"id":"session"}, "sessionId":"session"}
            elif method == "session/prompt":
                result = {"stopReason":"end_turn"}
            elif method == "turn/start":
                pathlib.Path(__file__).with_name("turn").write_text(json.dumps(req["params"]))
            send({"jsonrpc":"2.0", "id":req["id"], "result":result})
            if method == "turn/start":
                send({"method":"turn/completed", "params":{"turn":{"status":"completed"}}})
        """
        try script.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        return binary
    }

    private func launch(_ provider: RxCodeCore.AgentProvider, resume: Bool, hasBridge: Bool = true, ephemeral: Bool = false,
                        policy: BackendToolPolicy = .unrestricted) async throws -> RxCodeCore.JSONValue {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let binary = try makeClientFixture(in: dir)
        let backends = SDKBackendFactory.makeBackends(permissionServer: PermissionServer(),
                                                      claudeBinary: { binary.path }, codexBinary: { binary.path })
        let backend = try XCTUnwrap(backends[provider])
        let spec = ACPClientSpec(displayName: "Fixture", launch: .binary(path: binary.path, args: ["--client-settings"], env: [:]))
        let request = BackendSendRequest(
            streamId: UUID(), prompt: "hello", cwd: dir.path, sessionId: resume ? "session" : nil,
            model: nil, permissionMode: .default, isEphemeral: ephemeral, acpSpec: spec, clientSessionKey: UUID().uuidString,
            mcpServers: [.init(name: "settings-only", transport: .stdio, command: "/usr/bin/false")],
            ideBridgeCommand: hasBridge ? .init(command: "/usr/bin/true", args: ["bridge"]) : nil,
            toolPolicy: policy
        )
        var success = false
        for await event in await backend.send(request) {
            if case .result(let result) = event { success = !result.isError }
        }
        await backend.finalize(streamId: request.streamId)
        XCTAssertTrue(success, "\(provider) resume=\(resume)")
        return try RxCodeCore.JSONValue(jsonData: Data(contentsOf: dir.appendingPathComponent("trace")))
    }
}
