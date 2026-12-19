import Foundation
import RxCodeCore
import XCTest
@testable import RxCode

/// Covers Codex JSON-RPC item/token parsing and end-to-end Codex script-based
/// workspace file change detection across multi-message / parallel `exec-*` turns.
final class CodexTokenUsageTests: XCTestCase {

    func testThreadKeepsPluginSettingsWhenDisablingNativeServers() {
        let bridge: JSONValue = ["command": "/usr/bin/nc", "args": ["localhost", "1234"]]
        let servers: JSONValue = [
            "rxcode-ide": bridge,
            "NotionTeam": ["url": "https://example.test/mcp", "tool_timeout_sec": .null],
            "Local.Tools": ["command": "example", "enabled": true]
        ]
        let plugins: JSONValue = [
            "postman@postman": ["enabled": true],
            "existing@disabled": ["enabled": false]
        ]
        let config = CodexAppServer.bridgedThreadConfig(from: ["mcp_servers": servers, "plugins": plugins])
        XCTAssertEqual(config?["plugins"], plugins)
        XCTAssertEqual(config?["mcp_servers"], [
            "rxcode-ide": bridge,
            "NotionTeam": ["url": "https://example.test/mcp", "enabled": false],
            "Local.Tools": ["command": "example", "enabled": false]
        ])
        XCTAssertNil(CodexAppServer.bridgedThreadConfig(from: ["mcp_servers": [:]]))
    }

    func testMainAgentRequiresAnIsolatedConnectedBridgeAcrossInventoryPages() throws {
        let bridge: JSONValue = ["name": "rxcode-ide", "runtimeStatus": "connected"]
        let disabled: JSONValue = ["name": "optional", "runtimeStatus": "disabled"]
        var inventory = CodexAppServer.BridgedMCPInventory()
        XCTAssertEqual(try inventory.advance(after: ["data": [bridge], "nextCursor": "page2"], cwd: "/tmp"), .nextPage("page2"))
        XCTAssertEqual(try inventory.advance(after: ["data": [disabled]], cwd: "/tmp"), .ready)
        var rejected = CodexAppServer.BridgedMCPInventory()
        _ = try rejected.advance(after: ["data": [bridge], "nextCursor": "page2"], cwd: "/tmp")
        XCTAssertThrowsError(try rejected.advance(after: [
            "data": [["name": "late-entry", "runtimeStatus": "connected"]]
        ], cwd: "/tmp"))
        for page: JSONValue in [
            ["data": [disabled]],
            ["data": [["name": "rxcode-ide", "runtimeStatus": "failed"]]],
            ["data": [bridge, ["name": "postman-mcp", "runtimeStatus": "connected"]]],
            ["data": [["name": "rxcode-ide", "pluginId": "external", "runtimeStatus": "connected"]]],
            ["data": [["name": "postman-mcp", "runtimeStatus": "starting"]]]
        ] {
            var check = CodexAppServer.BridgedMCPInventory()
            XCTAssertThrowsError(try check.advance(after: page, cwd: "/tmp"))
        }
    }

    func testComputerUseInventoryAcceptsOnlyTheBundledPluginWhenAllowed() throws {
        let bridge: JSONValue = ["name": "rxcode-ide", "runtimeStatus": "connected"]
        let native: JSONValue = [
            "name": "cua_repl", "pluginId": "unified-computer-use@openai-bundled", "runtimeStatus": "connected"
        ]
        var allowed = CodexAppServer.BridgedMCPInventory(allowsComputerUse: true)
        XCTAssertEqual(try allowed.advance(after: ["data": [bridge, native]], cwd: "/tmp"), .ready)
        var disabled = CodexAppServer.BridgedMCPInventory()
        XCTAssertThrowsError(try disabled.advance(after: ["data": [bridge, native]], cwd: "/tmp"))
        var wrongOrigin = CodexAppServer.BridgedMCPInventory(allowsComputerUse: true)
        XCTAssertThrowsError(try wrongOrigin.advance(after: ["data": [bridge, [
            "name": "cua_repl", "pluginId": "unified-computer-use@local", "runtimeStatus": "connected"
        ]]], cwd: "/tmp"))

        let overrides = CodexAppServer.toolRoleOverrides(.mainAgent, allowsComputerUse: true)
        XCTAssertTrue(overrides.contains("features.shell_tool=false"))
        XCTAssertFalse(overrides.contains("features.computer_use=false"))
        XCTAssertFalse(overrides.contains("features.plugins=false"))
        XCTAssertTrue(CodexAppServer.toolRoleOverrides(.mainAgent).contains("features.computer_use=false"))
    }

    func testInventoryWaitsForAStartingBridge() throws {
        let starting: JSONValue = ["name": "rxcode-ide", "runtimeStatus": "starting"]
        let connected: JSONValue = ["name": "rxcode-ide", "runtimeStatus": "connected"]
        var inventory = CodexAppServer.BridgedMCPInventory()
        XCTAssertEqual(try inventory.advance(after: ["data": [starting], "nextCursor": "page2"], cwd: "/tmp"), .nextPage("page2"))
        XCTAssertEqual(try inventory.advance(after: ["data": []], cwd: "/tmp"), .retry)
        // Pagination restarts after a retry, so the same cursor is accepted again.
        XCTAssertEqual(try inventory.advance(after: ["data": [connected], "nextCursor": "page2"], cwd: "/tmp"), .nextPage("page2"))
        XCTAssertEqual(try inventory.advance(after: ["data": []], cwd: "/tmp"), .ready)

        var stuck = CodexAppServer.BridgedMCPInventory()
        for _ in 0..<CodexAppServer.BridgedMCPInventory.maxRetries {
            XCTAssertEqual(try stuck.advance(after: ["data": [starting]], cwd: "/tmp"), .retry)
        }
        XCTAssertThrowsError(try stuck.advance(after: ["data": [starting]], cwd: "/tmp"))
    }

    func testMCPLaunchOverridesDisablesRemotePluginsAndPipelinesPluginReads() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appending(path: "server")
        let script = #"""
        #!/usr/bin/python3
        import json
        import sys

        if "features.apps=false" not in sys.argv or "features.remote_plugin=false" not in sys.argv:
            sys.exit(2)

        pending_reads = []
        mcp_by_plugin = {
            "first": ["server-a"],
            "second": [],
            "third": ["server-b"],
        }

        for line in sys.stdin:
            req = json.loads(line)
            if "id" not in req:
                continue
            method = req["method"]
            if method == "initialize":
                print(json.dumps({"id": req["id"], "result": {}}), flush=True)
            elif method == "config/read":
                result = {
                    "config": {
                        "features": {"plugins": True, "remote_plugin": False},
                        "plugins": {"unified-computer-use@openai-bundled": {"enabled": True}},
                        "mcp_servers": {
                            "rxcode-ide": {"command": "/usr/bin/true", "enabled": True},
                            "native": {"url": "https://example.test/mcp", "enabled": True},
                        },
                    }
                }
                print(json.dumps({"id": req["id"], "result": result}), flush=True)
            elif method == "plugin/installed":
                result = {
                    "marketplaces": [
                        {
                            "name": "local",
                            "path": "/tmp/marketplace.json",
                            "plugins": [
                                {"id": "first@local", "name": "first", "enabled": True},
                                {"id": "second@local", "name": "second", "enabled": True},
                                {"id": "third@local", "name": "third", "enabled": True},
                                {"id": "off@local", "name": "off", "enabled": False},
                            ],
                        }
                    ],
                    "marketplaceLoadErrors": [],
                }
                print(json.dumps({"id": req["id"], "result": result}), flush=True)
            elif method == "plugin/read":
                pending_reads.append(req)
                if len(pending_reads) == 3:
                    for item in reversed(pending_reads):
                        name = item["params"]["pluginName"]
                        print(json.dumps({
                            "id": item["id"],
                            "result": {"plugin": {"mcpServers": mcp_by_plugin[name]}},
                        }), flush=True)
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let server = CodexAppServer(executableURL: executable)
        let overrides = try await server.mcpLaunchOverrides(
            binary: executable.path,
            cwd: directory.path,
            overrides: ["-c", #"mcp_servers.rxcode-ide={command="/usr/bin/true"}"#]
        )

        XCTAssertTrue(overrides.contains("features.apps=false"))
        XCTAssertTrue(overrides.contains("features.remote_plugin=false"))
        XCTAssertTrue(overrides.contains(
            #"plugins={"first@local"={"mcp_servers"={"server-a"={"enabled"=false}}},"third@local"={"mcp_servers"={"server-b"={"enabled"=false}}},"unified-computer-use@openai-bundled"={"mcp_servers"={"cua_repl"={"enabled"=false}}}}"#
        ))

        let optedIn = try await server.mcpLaunchOverrides(
            binary: executable.path, cwd: directory.path,
            overrides: ["-c", #"mcp_servers.rxcode-ide={command="/usr/bin/true"}"#],
            allowsComputerUse: true, computerUsePluginOnly: true
        )
        XCTAssertTrue(optedIn.contains(
            #"plugins={"first@local"={"enabled"=false},"second@local"={"enabled"=false},"third@local"={"enabled"=false},"unified-computer-use@openai-bundled"={"mcp_servers"={"cua_repl"={"default_tools_approval_mode"="prompt"}}}}"#
        ))
    }

    func testRateLimitReadWaitsForTheAccountResponse() async throws {
        let usage = try await readRateLimits(replies: [
            #"{"id":1,"result":{}}"#,
            #"{"method":"account/rateLimits/updated","params":{"rateLimits":{"primary":null,"secondary":null}}}"#,
            #"{"id":99,"error":{"message":"unrelated"}}"#,
            #"{"id":"2","result":{"rateLimitsByLimitId":{"codex":{"secondary":{"usedPercent":37,"windowDurationMins":10080,"resetsAt":2000000000}}}}}"#
        ])
        XCTAssertEqual(usage.sevenDayPercent, 37)
        XCTAssertFalse(usage.hasFiveHourLimit)
    }

    func testRateLimitReadFinishesOnHandshakeAndAccountErrorsWithStdoutStillOpen() async throws {
        for id in [1, 2] {
            var replies = id == 1 ? [] : [#"{"id":1,"result":{}}"#]
            replies.append(#"{"id":\#(id),"error":{"code":-32000,"message":"Request rejected"}}"#)
            do {
                _ = try await readRateLimits(replies: replies, expectedMethods: id == 1
                    ? ["initialize"] : ["initialize", "initialized", "account/rateLimits/read"])
                XCTFail("Expected the error for request \(id)")
            } catch CodexAppServer.CodexError.rateLimitsFailed(let detail) {
                XCTAssertEqual(detail, "Request rejected")
            }
        }
    }

    func testRateLimitReadTimesOutWhenTheServerStaysSilent() async throws {
        do {
            _ = try await readRateLimits(replies: [], expectedMethods: ["initialize"], timeout: .milliseconds(100))
            XCTFail("Expected the usage request to time out")
        } catch CodexAppServer.CodexError.rateLimitsFailed(let detail) {
            XCTAssertEqual(detail, "The app server timed out.")
        }
    }

    func testUsageLaunchCanReadPathWhenTheShellKeepsStdoutOpen() async throws {
        let shell = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: shell) }
        let script = """
        #!/bin/sh
        echo 'Loading shell profile'
        export PATH='/Example Tools/bin:/usr/bin:/bin'
        eval "$2"
        exec /bin/sleep 20
        """
        try script.write(to: shell, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shell.path)
        let start = ContinuousClock.now
        let path = await ShellPathResolver.readLoginShellPath(executable: shell.path, timeout: .seconds(3))
        XCTAssertEqual(path, "/Example Tools/bin:/usr/bin:/bin")
        XCTAssertLessThan(start.duration(to: .now), .seconds(10))
    }

    private func readRateLimits(
        replies: [String],
        expectedMethods: [String] = ["initialize", "initialized", "account/rateLimits/read"],
        timeout: Duration = .seconds(2)
    ) async throws -> RateLimitUsage {
        let stdin = Pipe(), stdout = Pipe()
        for reply in replies {
            try stdout.fileHandleForWriting.write(contentsOf: Data((reply + "\n").utf8))
        }
        defer {
            try? stdout.fileHandleForWriting.close()
            try? stdin.fileHandleForWriting.close()
            let requests = String(decoding: stdin.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let methods = requests.split(separator: "\n").compactMap { CodexAppServer.decodeObject(String($0))?["method"]?.stringValue }
            XCTAssertEqual(methods, expectedMethods)
        }
        return try await CodexAppServer().readRateLimits(
            stdin: stdin.fileHandleForWriting, stdout: stdout.fileHandleForReading, timeout: timeout
        )
    }

    @MainActor
    func testStructuredEditSnapshotsPreserveOriginalAndCurrentStep() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let existing = root.appendingPathComponent("existing.txt")
        let created = root.appendingPathComponent("new.txt")
        try "before".write(to: existing, atomically: true, encoding: .utf8)

        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let key = UUID().uuidString
        app.updateState(key) {
            $0.isStreaming = true
            $0.activeStreamId = UUID()
        }
        let patch: [String: JSONValue] = ["changes": [
            ["path": .string(existing.path)], ["path": .string(created.path)]
        ]]
        app.beginToolCall(id: "patch", name: "Edit", for: key)
        await app.applyToolCallInput(id: "patch", input: patch, for: key)
        try "after".write(to: existing, atomically: true, encoding: .utf8)
        try "created".write(to: created, atomically: true, encoding: .utf8)
        for file in [existing, created] {
            app.beginToolCall(id: file.path, name: "Write", for: key)
            await app.applyToolCallInput(id: file.path, input: ["file_path": .string(file.path)], for: key)
        }

        let state = app.stateForSession(key)
        XCTAssertEqual(state.editingFileSnapshots[existing.path] ?? nil, "before")
        XCTAssertTrue(state.editingFileSnapshots.keys.contains(created.path))
        XCTAssertNil(state.editingFileSnapshots[created.path] ?? nil)
        XCTAssertEqual(state.latestStepSnapshots[existing.path] ?? nil, "after")
        XCTAssertEqual(state.latestStepSnapshots[created.path] ?? nil, "created")
    }

    @MainActor
    func testCodexTurnRecoversMissingCommandAndPatchResults() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let scriptFile = root.appendingPathComponent("script.txt")
        let patchFile = root.appendingPathComponent("patch.txt")
        let completedFile = root.appendingPathComponent("completed.txt")
        try "before\n".write(to: scriptFile, atomically: true, encoding: .utf8)
        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let backend = MockAgentBackend(provider: .codex)
        app.agentBackendOverrides[.codex] = backend
        let project = Project(name: "Test", path: root.path)
        app.projects = [project]
        let thread = UUID().uuidString
        func patch(_ url: URL) -> [String: JSONValue] {
            ["type": "fileChange", "status": "inProgress", "changes": [
                ["path": .string(url.path), "kind": ["type": "add"], "diff": "created\n"]
            ]]
        }
        await backend.enqueueScript([
            .systemInit(sessionId: thread),
            .init(delay: 0, event: .toolCallStarted(id: "script", name: "Bash")),
            .init(delay: 0, event: .toolCallInput(id: "script", input: [
                "type": "commandExecution", "command": "python3 update.py", "status": "inProgress"
            ])),
            .init(delay: 0, event: .toolCallStarted(id: "patch", name: "Edit")),
            .init(delay: 0, event: .toolCallInput(id: "patch", input: patch(patchFile))),
            .init(delay: 0, event: .toolCallStarted(id: "completed", name: "Edit")),
            .init(delay: 0, event: .toolCallInput(id: "completed", input: patch(completedFile))),
            .init(delay: 0.02, event: .user(UserMessage(toolUseId: "completed", content: "", isError: false))) {
                let registration = await MainActor.run { app.shellTrackerBeginTasks.values.first }
                await registration?.value
                try "after\n".write(to: scriptFile, atomically: true, encoding: .utf8)
                try "created\n".write(to: patchFile, atomically: true, encoding: .utf8)
                try "created\n".write(to: completedFile, atomically: true, encoding: .utf8)
            },
            .init(delay: 0, event: .textDelta("Finished.")),
            .result(sessionId: thread, delay: 0)
        ], forCwd: root.path)

        let outcome = try await app.sendCrossProject(
            projectId: project.id, threadId: nil, prompt: "Update files", agentProvider: .codex,
            waitForResponse: true, timeoutSeconds: 45, includeIDEMCP: false
        )
        XCTAssertNil(outcome.error)
        let key = outcome.threadId
        XCTAssertTrue(app.threadHasDiffPreview(sessionId: key))
        let preview = await app.loadThreadDiffPreview(sessionId: key)
        XCTAssertEqual(Set(preview.map(\.name)), ["script.txt", "patch.txt", "completed.txt"])
        XCTAssertEqual(Set(preview.filter(\.containsWrite).map(\.name)), ["patch.txt", "completed.txt"])
        XCTAssertEqual(preview.first { $0.name == "completed.txt" }?.hunks.count, 1)
        let script = try XCTUnwrap(preview.first { $0.name == "script.txt" })
        XCTAssertEqual(script.originalContent, "before\n")
        XCTAssertEqual(script.modifiedContent, "after\n")
        let calls = app.stateForSession(key).messages.flatMap(\.toolCalls)
        XCTAssertEqual(calls.first { $0.id == "script" }?.detectedShellFileChanges.map(\.fileName), ["script.txt"])
        XCTAssertNotNil(calls.first { $0.id == "patch" }?.result)
        XCTAssertEqual(app.threadStore.loadDetectedToolChanges(sessionId: key)["script"]?.count, 1)
    }

    @MainActor
    func testCodexOverlappingScriptExecutionsAcrossSplitMessagesRecordFileChanges() async throws {
        let repoURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("rxcode-codex-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repoURL) }

        func git(_ arguments: String...) async throws {
            if let error = await GitHelper.runWithError(arguments, at: repoURL.path) {
                throw AppError.streamFailed(error)
            }
        }
        try await git("init", "-q")
        let mapsDir = repoURL.appendingPathComponent("src/maps", isDirectory: true)
        try FileManager.default.createDirectory(at: mapsDir, withIntermediateDirectories: true)
        let trackedFile = mapsDir.appendingPathComponent("studio.ts")
        let generatedFile = mapsDir.appendingPathComponent("generated.ts")
        try "export const mapVersion = 1\n".write(to: trackedFile, atomically: true, encoding: .utf8)
        try await git("add", ".")
        try await git("-c", "user.email=test@rxcode.local", "-c", "user.name=RxCode Test",
                      "-c", "commit.gpgSign=false", "-c", "core.hooksPath=/dev/null", "commit", "-qm", "seed")

        let appState = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let backend = MockAgentBackend(provider: .codex)
        appState.agentBackendOverrides[.codex] = backend

        let project = Project(name: "MaoStudio", path: repoURL.path)
        appState.projects = [project]

        let codexSessionId = "codex-thread-\(UUID().uuidString)"
        let wrappedPy = """
        /bin/zsh -lc "python3 - <<'PY'
        from pathlib import Path
        Path('src/maps/studio.ts').write_text('export const mapVersion = 2\\n')
        Path('src/maps/generated.ts').write_text('export const generated = true\\n')
        PY"
        """
        let repoPath = repoURL.path

        await backend.enqueueScript([
            .systemInit(sessionId: codexSessionId, delay: 0.01),
            // 1. Start `exec-1` (Codex commandExecution with initially sparse input, populated at completion).
            MockAgentBackend.Step(
                delay: 0.02,
                event: .assistant(AssistantMessage(
                    id: "exec-1",
                    role: "assistant",
                    content: [.toolUse(id: "exec-1", name: "Bash", input: [
                        "type": .string("commandExecution"),
                        "command": .string(wrappedPy),
                        "cwd": .string(repoPath),
                    ])],
                    usage: nil
                ))
            ),
            // 2. Start parallel read-only `exec-2` and complete `exec-2` first -> sets `needsNewMessage = true`.
            MockAgentBackend.Step(
                delay: 0.04,
                event: .assistant(AssistantMessage(
                    id: "exec-2",
                    role: "assistant",
                    content: [.toolUse(id: "exec-2", name: "Bash", input: [
                        "type": .string("commandExecution"),
                        "command": .string("/bin/zsh -lc 'git status --short'"),
                        "cwd": .string(repoPath),
                    ])],
                    usage: nil
                ))
            ),
            MockAgentBackend.Step(
                delay: 0.02,
                event: .user(UserMessage(
                    toolUseId: "exec-2",
                    content: "",
                    isError: false
                ))
            ),
            // 3. Emit assistant commentary AFTER `exec-2` completed -> splits into a NEW `ChatMessage` bubble
            //    while `exec-1` in the EARLIER bubble is still running (`result == nil`)!
            .assistantText("Updating studio maps via Python script…", delay: 0.04),
            // 4. Apply the script's file changes while `exec-1` is active, then emit
            //    Codex's completion `toolCallInput` sync + `UserMessage` result for `exec-1`.
            MockAgentBackend.Step(
                delay: 0.05,
                event: .toolCallInput(id: "exec-1", input: [
                    "type": .string("commandExecution"),
                    "command": .string(wrappedPy),
                    "cwd": .string(repoPath),
                    "status": .string("completed"),
                ]),
                sideEffect: {
                    // The tracker seeds its Git baseline asynchronously after the turn starts.
                    let registration = await MainActor.run { appState.shellTrackerBeginTasks.values.first }
                    await registration?.value
                    try "export const mapVersion = 2\n".write(to: trackedFile, atomically: true, encoding: .utf8)
                    try "export const generated = true\n".write(to: generatedFile, atomically: true, encoding: .utf8)
                }
            ),
            MockAgentBackend.Step(
                delay: 0.02,
                event: .user(UserMessage(
                    toolUseId: "exec-1",
                    content: "updated maps\n",
                    isError: false
                ))
            ),
            .assistantText("Done updating maps.", delay: 0.04),
            .result(sessionId: codexSessionId, delay: 0.02),
        ], forCwd: repoPath)

        let outcome = try await appState.sendCrossProject(
            projectId: project.id,
            threadId: nil,
            prompt: "Update mao studio maps",
            agentProvider: .codex,
            waitForResponse: true,
            timeoutSeconds: 45,
            includeIDEMCP: false
        )

        guard outcome.done, outcome.error == nil else {
            XCTFail(outcome.error ?? "The mock Codex turn did not complete")
            return
        }
        let threadKey = outcome.threadId
        await appState.awaitPendingShellDetections(for: threadKey)

        // Verify ThreadStore recorded both script-modified and script-created files for "This thread".
        let recordedEdits = appState.threadStore.fetchFileEdits(sessionId: threadKey)
        let recordedNames = Set(recordedEdits.map { URL(fileURLWithPath: $0.path).lastPathComponent })
        XCTAssertEqual(recordedNames, ["studio.ts", "generated.ts"])

        let studioEdit = try XCTUnwrap(recordedEdits.first { $0.path.hasSuffix("src/maps/studio.ts") })
        XCTAssertFalse(studioEdit.containsWrite)
        XCTAssertEqual(studioEdit.originalContent, "export const mapVersion = 1\n")
        XCTAssertEqual(studioEdit.modifiedContent, "export const mapVersion = 2\n")

        let generatedEdit = try XCTUnwrap(recordedEdits.first { $0.path.hasSuffix("src/maps/generated.ts") })
        XCTAssertTrue(generatedEdit.containsWrite)
        XCTAssertEqual(generatedEdit.modifiedContent, "export const generated = true\n")

        // Verify `exec-1` survived the mid-turn message split, retained its result, and received inline chat diffs!
        let allTools = (appState.sessionStates[threadKey]?.messages ?? []).flatMap(\.toolCalls)
        let exec1 = try XCTUnwrap(allTools.first { $0.id == "exec-1" })
        XCTAssertEqual(exec1.result, "updated maps\n")
        let inlineChangedNames = Set(exec1.detectedShellFileChanges.map { URL(fileURLWithPath: $0.path).lastPathComponent })
        XCTAssertEqual(inlineChangedNames, ["studio.ts", "generated.ts"])
    }

    private func breakdown(input: Int, cached: Int, output: Int, reasoning: Int = 0) -> JSONValue {
        .object([
            "totalTokens": .number(Double(input + output)),
            "inputTokens": .number(Double(input)),
            "cachedInputTokens": .number(Double(cached)),
            "outputTokens": .number(Double(output)),
            "reasoningOutputTokens": .number(Double(reasoning)),
        ])
    }

    private func params(total: JSONValue, last: JSONValue) -> [String: JSONValue] {
        [
            "threadId": .string("thread-1"),
            "turnId": .string("turn-1"),
            "tokenUsage": .object([
                "total": total,
                "last": last,
                "modelContextWindow": .number(272_000),
            ]),
        ]
    }

    func testBreakdownSplitsCachedInputAndDoesNotDoubleCountReasoning() throws {
        let parsed = try XCTUnwrap(CodexAppServer.tokenUsageBreakdowns(from: params(
            total: breakdown(input: 1_000, cached: 800, output: 150, reasoning: 50),
            last: breakdown(input: 1_000, cached: 800, output: 150, reasoning: 50)
        )))
        XCTAssertEqual(parsed.total.inputTokens, 200)
        XCTAssertEqual(parsed.total.cacheReadInputTokens, 800)
        XCTAssertEqual(parsed.total.outputTokens, 150)
        XCTAssertEqual(parsed.total.cacheCreationInputTokens, 0)
    }

    func testTurnUsageIsDeltaFromPreTurnBaseline() throws {
        // Earlier turns already accrued 5,000 input (4,000 cached) / 300 output.
        let first = try XCTUnwrap(CodexAppServer.tokenUsageBreakdowns(from: params(
            total: breakdown(input: 6_000, cached: 4_500, output: 400),
            last: breakdown(input: 1_000, cached: 500, output: 100)
        )))
        let baseline = try XCTUnwrap(CodexAppServer.usageDelta(from: first.last, to: first.total))
        let second = try XCTUnwrap(CodexAppServer.tokenUsageBreakdowns(from: params(
            total: breakdown(input: 7_500, cached: 5_500, output: 600),
            last: breakdown(input: 1_500, cached: 1_000, output: 200)
        )))

        let turn = try XCTUnwrap(CodexAppServer.usageDelta(from: baseline, to: second.total))
        XCTAssertEqual(turn.inputTokens, 1_000)
        XCTAssertEqual(turn.cacheReadInputTokens, 1_500)
        XCTAssertEqual(turn.outputTokens, 300)
    }

    func testUsageDeltaIsNilWhenNothingAccrued() {
        let usage = CodexAppServer.codexUsageBreakdown([
            "inputTokens": .number(10), "outputTokens": .number(5),
        ])
        XCTAssertNil(CodexAppServer.usageDelta(from: usage, to: usage))
    }

    func testFetchRateLimitsReadsFromAppServerWithoutOAuth() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let executable = directory.appending(path: "codex")
        let script = #"""
        #!/usr/bin/python3
        import json, sys

        if sys.argv[1:4] != ["app-server", "--listen", "stdio://"]:
            sys.exit(2)

        for line in sys.stdin:
            msg = json.loads(line)
            if "id" not in msg:
                continue
            method = msg.get("method")
            if method == "initialize":
                print(json.dumps({"id": msg["id"], "result": {}}), flush=True)
            elif method == "account/rateLimits/read":
                print(json.dumps({
                    "id": msg["id"],
                    "result": {
                        "rateLimitsByLimitId": {
                            "codex": {
                                "limitId": "codex",
                                "primary": {
                                    "usedPercent": 14,
                                    "windowDurationMins": 300,
                                    "resetsAt": 1797254042
                                },
                                "secondary": {
                                    "usedPercent": 70,
                                    "windowDurationMins": 10080,
                                    "resetsAt": 1797858842
                                }
                            }
                        }
                    }
                }), flush=True)
                break
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

        let server = CodexAppServer(executableURL: executable)
        let fetched = await server.fetchRateLimits()
        let usage = try XCTUnwrap(fetched)
        XCTAssertEqual(usage.fiveHourPercent, 14)
        XCTAssertEqual(usage.sevenDayPercent, 70)
        XCTAssertEqual(usage.fiveHourResetsAt, Date(timeIntervalSince1970: 1_797_254_042))
        XCTAssertEqual(usage.sevenDayResetsAt, Date(timeIntervalSince1970: 1_797_858_842))
    }
}
