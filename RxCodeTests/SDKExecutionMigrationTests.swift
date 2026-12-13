import AgentManagementUI
import Foundation
import RxAgentClients
import RxAgentCore
import RxCodeCore
import XCTest
@testable import RxCode

final class SDKExecutionMigrationTests: XCTestCase {
    func testIndependentPerProviderRolloutAndRollbackControls() {
        let suiteName = "test.sdk.rollout.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Default: all three CLI providers run on RxAgentSDK 1.8.0.
        XCTAssertTrue(AppState.isAgentSDKEnabled(for: .claudeCode, defaults: defaults, environment: [:]))
        XCTAssertTrue(AppState.isAgentSDKEnabled(for: .acp, defaults: defaults, environment: [:]))
        XCTAssertTrue(AppState.isAgentSDKEnabled(for: .codex, defaults: defaults, environment: [:]))

        // Roll back only Codex while keeping Claude Code and ACP on SDK.
        defaults.set(false, forKey: AppState.useAgentSDKProviderDefaultsKey(for: .codex))
        XCTAssertTrue(AppState.isAgentSDKEnabled(for: .claudeCode, defaults: defaults, environment: [:]))
        XCTAssertTrue(AppState.isAgentSDKEnabled(for: .acp, defaults: defaults, environment: [:]))
        XCTAssertFalse(AppState.isAgentSDKEnabled(for: .codex, defaults: defaults, environment: [:]))

        // Global rollback disables all providers unless overridden per provider.
        defaults.removeObject(forKey: AppState.useAgentSDKProviderDefaultsKey(for: .codex))
        defaults.set(false, forKey: AppState.useAgentSDKDefaultsKey)
        XCTAssertFalse(AppState.isAgentSDKEnabled(for: .claudeCode, defaults: defaults, environment: [:]))
        XCTAssertFalse(AppState.isAgentSDKEnabled(for: .acp, defaults: defaults, environment: [:]))
        XCTAssertFalse(AppState.isAgentSDKEnabled(for: .codex, defaults: defaults, environment: [:]))

        // Environment variable overrides defaults cleanly.
        XCTAssertTrue(AppState.isAgentSDKEnabled(
            for: .claudeCode, defaults: defaults, environment: ["RXCODE_AGENT_SDK_PROVIDER": "claudeCode"]
        ))
        XCTAssertFalse(AppState.isAgentSDKEnabled(
            for: .acp, defaults: defaults, environment: ["RXCODE_AGENT_SDK_PROVIDER": "claudeCode"]
        ))
        XCTAssertFalse(AppState.isAgentSDKEnabled(
            for: .claudeCode, defaults: defaults, environment: ["RXCODE_AGENT_SDK_PROVIDER": "none"]
        ))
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
            clientSessionKey: "thread-1",
            acpSpec: nil
        )
        var missingResult: ResultEvent?
        for await event in acpBackend.send(missingReq) {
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
            clientSessionKey: "thread-2",
            acpSpec: disabledSpec
        )
        var disabledResult: ResultEvent?
        for await event in acpBackend.send(disabledReq) {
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
            func send(_ request: AgentSendRequest) -> AsyncStream<AgentEvent> {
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
        backend.cancel(streamId: streamID)
        var result: ResultEvent?
        for await event in stream {
            if case .result(let r) = event { result = r }
        }
        await backend.finalize(streamId: streamID)

        let count = await spy.sendCount
        XCTAssertEqual(count, 0, "Cancelled startup must never submit a delayed prompt.")
        XCTAssertEqual(result?.isError, false)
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
