import Foundation
import RxCodeCore
import XCTest
@testable import RxCode

@MainActor
final class FlowcyLintRunnerTests: XCTestCase {
    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func script(_ text: String) throws -> FlowcyLintRunner {
        let url = try folder().appending(path: "flowcylint")
        let script = """
        #!/bin/zsh
        set -eu
        function parse {
            id=$(echo "$1" | /usr/bin/plutil -extract id raw -o - -)
            scan=$(echo "$1" | /usr/bin/plutil -extract params.scanId raw -o - -)
        }
        function finding {
            printf '%s' '{"jsonrpc":"2.0","method":"finding","params":{"scanId":"'
            sleep 0.02
            printf '%s%s\\n' "$scan" '","finding":{"path":"foo.go","rule":"max-file-lines","severity":"error","message":"401 lines","range":{"start":{"line":0,"character":0},"end":{"line":0,"character":1}}}}}'
        }
        function complete {
            printf '{"jsonrpc":"2.0","id":%s,"result":{"scanId":"%s","exitCode":0,"findings":null,"coverage":null}}\\n' "$id" "$scan"
        }
        \(text)
        """
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return FlowcyLintRunner { url }
    }

    func testInterruptedScanRetainsPartialFindingsAndReconnects() async throws {
        let runner = try script("""
        read -r line
        parse "$line"
        if [[ -f "$0.ran" ]]; then
            complete
        else
            touch "$0.ran"
            /usr/bin/head -c 262144 /dev/zero >&2
            finding
            exit 2
        fi
        """)
        let interrupted = try await runner.scan(root: "/")
        XCTAssertEqual(interrupted.exitCode, 2)
        XCTAssertEqual(interrupted.findings.map(\.path), ["foo.go"])
        XCTAssertNotNil(interrupted.failure)
        let recovered = try await runner.scan(root: "/")
        XCTAssertEqual(recovered.exitCode, 0)
        XCTAssertTrue(recovered.findings.isEmpty)
        XCTAssertNotEqual(recovered.scanId, interrupted.scanId)
    }

    func testCancellingPreviewDoesNotInterruptChat() async throws {
        let runner = try script("""
        read -r line
        parse "$line"
        preview=$scan
        finding
        read -r line
        parse "$line"
        chat=$scan
        chat_id=$id
        finding
        read -r line
        parse "$line"
        [[ "$scan" == "$preview" && "$line" == *cancel* && "$chat" != "$preview" ]] || exit 42
        scan=$chat
        id=$chat_id
        complete
        """)
        let (previewStarted, previewSignal) = AsyncStream<Void>.makeStream()
        let (chatStarted, chatSignal) = AsyncStream<Void>.makeStream()
        let preview = Task {
            defer { previewSignal.finish() }
            return try await runner.scan(root: "/preview") { _ in previewSignal.yield(()) }
        }
        for await _ in previewStarted { break }
        let chat = Task {
            defer { chatSignal.finish() }
            return try await runner.scan(root: "/chat", changed: true) { _ in chatSignal.yield(()) }
        }
        for await _ in chatStarted { break }
        preview.cancel()
        do {
            _ = try await preview.value
            XCTFail("Expected cancellation")
        } catch is CancellationError { }
        let result = try await chat.value
        XCTAssertEqual(result.exitCode, 0)
    }

    func testUTF16SelectionHandlesEmojiAndCRLF() {
        let source = "😀\r\n🙂hello\nend" as NSString
        let position = LintRange(start: .init(line: 1, character: 2), end: .init(line: 1, character: 7))
        XCTAssertEqual(position.selection(in: source), NSRange(location: 6, length: 5))
        let stale = LintRange(start: .init(line: 0, character: 3), end: .init(line: 0, character: 4))
        XCTAssertNil(stale.selection(in: source))
    }

    func testFolderSplitUsesRunnerEligibilityWhenAvailable() throws {
        let finding = #"{"rule":"max-folder-files","severity":"error","path":"src","message":"21 files","range":{"start":{"line":0,"character":0},"end":{"line":0,"character":0}}"#
        func decode(_ flag: String) throws -> LintFinding {
            try JSONDecoder().decode(LintFinding.self, from: Data((finding + flag + "}").utf8))
        }
        XCTAssertTrue(try decode("").offersSplit)
        XCTAssertTrue(try decode(#","canReviewSplit":true"#).offersSplit)
        XCTAssertFalse(try decode(#","canReviewSplit":false"#).offersSplit)
    }

    func testInheritDeletesOnlySelectedOverride() {
        let workspace = LintWorkspace(root: "/")
        workspace.set("enabled", to: true)
        workspace.set("maxFiles", to: 20, option: true)
        workspace.set("enabled", to: nil)
        XCTAssertNil(workspace.override("enabled"))
        XCTAssertEqual(workspace.override("maxFiles", option: true), 20)
        workspace.set("maxFiles", to: nil, option: true)
        XCTAssertNil(workspace.draft["rules"]?[workspace.selectedRule])
        workspace.stop()
    }

    func testSourceEditorFallsBackToJSONOnlyForMissingMethod() async throws {
        let runner = try script("""
        read -r line
        id=$(echo "$line" | /usr/bin/plutil -extract id raw -o - -)
        printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"unknown method"}}\\n' "$id"
        """)
        let draft: [String: JSONValue] = ["schemaVersion": 1, "afterTurn": true]
        let source = try await runner.source(for: draft)
        XCTAssertEqual(source.format, .json)
        let parsed = try await runner.parse(source)
        XCTAssertEqual(parsed, draft)

        let invalid = try script("""
        read -r line
        id=$(echo "$line" | /usr/bin/plutil -extract id raw -o - -)
        printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32000,"message":"invalid draft"}}\\n' "$id"
        """)
        do {
            _ = try await invalid.source(for: draft)
            XCTFail("A formatting error must not silently switch editors")
        } catch let error as LintRunnerError {
            XCTAssertEqual(error.code, -32000)
        }
    }

    func testInstalledRunnerRoundTripsLanguageServerYAMLAndPreservesDraftOnFailure() async throws {
        guard let path = ProcessInfo.processInfo.environment["FLOWCYLINT_PATH"] else {
            throw XCTSkip("Set FLOWCYLINT_PATH to exercise a packaged runner.")
        }
        let root = try folder()
        let runner = FlowcyLintRunner { URL(fileURLWithPath: path) }
        let workspace = LintWorkspace(root: root.path, runner: runner)
        workspace.load(scope: "project", projectOnly: true)
        while workspace.busy { try await Task.sleep(for: .milliseconds(20)) }
        let policy = try XCTUnwrap(workspace.policy)
        let servers = policy.catalog.filter(\.isLanguageServer)
        XCTAssertEqual(Set(servers.map(\.sidebarTitle)), ["Go", "Swift", "JavaScript", "TypeScript", "Python"])
        let python = try XCTUnwrap(servers.first { $0.id == "lsp-python" })
        XCTAssertEqual(python.keys.first, "server")
        XCTAssertTrue(python.schema["properties"]?["server"]?["enum"]?.arrayValue?.contains("ruff") == true)
        workspace.selectedRule = python.id
        let source = LintPolicySource(format: .yaml, text: """
        schemaVersion: 1
        rules:
          lsp-python:
            enabled: true
            options:
              server: ruff
              checks: [F401]
              include: ["src/**/*.py"]
              minimumSeverity: error
        """)
        try await workspace.useSource(source)
        XCTAssertTrue(workspace.dirty)
        XCTAssertEqual(workspace.setting?.enabled, true)
        XCTAssertEqual(workspace.setting?.options["server"], "ruff")
        XCTAssertEqual(workspace.setting?.options["checks"], ["F401"])
        XCTAssertEqual(workspace.setting?.sources["options.server"], "project")
        XCTAssertEqual(workspace.resolved?.effective["lsp-go"]?.enabled, false)
        let formatted = try await workspace.source()
        XCTAssertEqual(formatted.format, .yaml)
        XCTAssertTrue(formatted.text.contains("lsp-python:"))
        let draft = workspace.draft
        try await workspace.useSource(formatted)
        XCTAssertEqual(workspace.draft, draft)

        for invalid in ["rules: [", source.text.replacingOccurrences(of: "ruff", with: "gopls")] {
            do {
                try await workspace.useSource(.init(format: .yaml, text: invalid))
                XCTFail("Invalid YAML or an incompatible server was accepted")
            } catch is LintRunnerError {}
            XCTAssertEqual(workspace.draft, draft)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: ".rxcode").path))
    }

    func testInstalledRunnerPreviewAndRevisionConflict() async throws {
        guard let path = ProcessInfo.processInfo.environment["FLOWCYLINT_PATH"] else {
            throw XCTSkip("Set FLOWCYLINT_PATH to exercise a packaged runner.")
        }
        let root = try folder()
        let runner = FlowcyLintRunner { URL(fileURLWithPath: path) }
        let settings = try await runner.policy(root: root.path, projectOnly: true)
        var draft = settings.document
        draft["rules"] = ["max-folder-files": ["enabled": true, "options": ["maxFiles": 1]]]
        for name in ["a.go", "b.go"] {
            try "package x\n".write(to: root.appending(path: name), atomically: true, encoding: .utf8)
        }
        let preview = try await runner.scan(root: root.path, projectOnly: true, draft: draft)
        XCTAssertEqual(preview.findings.map(\.rule), ["max-folder-files"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: ".rxcode/lint.yaml").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: ".rxcode/lint.json").path))
        let saved = try await runner.policy(root: root.path, projectOnly: true, draft: draft, saving: settings.revision)
        XCTAssertEqual(saved.effective["max-folder-files"]?.sources["enabled"], "project")
        do {
            _ = try await runner.policy(root: root.path, projectOnly: true, draft: draft, saving: settings.revision)
            XCTFail("Stale revision accepted")
        } catch is LintRunnerError { }
    }

    func testInstalledRunnerScopePrecedenceAndProjectOnly() async throws {
        guard let path = ProcessInfo.processInfo.environment["FLOWCYLINT_PATH"] else {
            throw XCTSkip("Set FLOWCYLINT_PATH to exercise a packaged runner.")
        }
        let sandbox = try folder()
        let entry = sandbox.appending(path: "fixture")
        try FileManager.default.createSymbolicLink(at: sandbox.appending(path: "lint"), withDestinationURL: URL(fileURLWithPath: path))
        try """
        #!/bin/zsh
        export HOME="${0:h}/user"
        exec "${0:h}/lint" "$@"
        """.write(to: entry, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: entry.path)
        let runner = FlowcyLintRunner { entry }
        let root = try folder().path
        let initial = try await runner.policy(root: root, scope: "global")
        var personal = initial.document
        personal["rules"] = ["max-folder-files": ["enabled": true]]
        let saved = try await runner.policy(root: root, scope: "global", draft: personal, saving: initial.revision)
        XCTAssertTrue(saved.effective["max-folder-files"]?.enabled == true)
        let inherited = try await runner.policy(root: root)
        XCTAssertEqual(inherited.effective["max-folder-files"]?.sources["enabled"], "global")
        let team = try await runner.policy(root: root, projectOnly: true)
        XCTAssertEqual(team.effective["max-folder-files"]?.sources["enabled"], "catalog")
        var draft = inherited.document
        draft["afterTurn"] = true
        draft["rules"] = ["max-folder-files": ["enabled": false], "lsp-python": ["options": ["server": "ruff"]]]
        let disabled = try await runner.policy(root: root, draft: draft, saving: inherited.revision)
        XCTAssertTrue(disabled.effective["max-folder-files"]?.enabled == false)
        let workspace = LintWorkspace(root: root, runner: runner)
        workspace.load(scope: "global", projectOnly: false)
        while workspace.busy { try await Task.sleep(for: .milliseconds(20)) }
        workspace.selectedRule = "lsp-python"
        XCTAssertEqual(workspace.resolved?.afterTurn, true)
        XCTAssertFalse(workspace.afterTurnSelection)
        XCTAssertEqual(workspace.setting?.options["server"], "ruff")
        XCTAssertEqual(workspace.optionSelection("server", defaultValue: "pyright-langserver"), "pyright-langserver")
        workspace.set("server", to: "basedpyright-langserver", option: true)
        XCTAssertEqual(workspace.optionSelection("server", defaultValue: "pyright-langserver"), "basedpyright-langserver")
        workspace.stop()
        let reset = try await runner.policy(root: root, draft: inherited.document, saving: disabled.revision)
        XCTAssertEqual(reset.effective["max-folder-files"]?.sources["enabled"], "global")
    }

    func testInstalledRunnerReviewedSplitRejectsEditsBeforeApplying() async throws {
        guard let path = ProcessInfo.processInfo.environment["FLOWCYLINT_PATH"] else {
            throw XCTSkip("Set FLOWCYLINT_PATH to exercise a packaged runner.")
        }
        let runner = FlowcyLintRunner { URL(fileURLWithPath: path) }
        let root = try folder()
        let target = root.appending(path: "src")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try "module example.com/lint\n\ngo 1.24\n".write(to: root.appending(path: "go.mod"), atomically: true, encoding: .utf8)
        for number in 1...4 {
            let code = "package src\nfunc Run\(number)() int { return \(number) }\n"
            try code.write(to: target.appending(path: "run\(number).go"), atomically: true, encoding: .utf8)
        }
        let proposal = try await runner.previewSplit(root: root.path, path: "src", limit: 3)
        XCTAssertEqual(proposal.moves.count, 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path).count, 4)
        XCTAssertTrue(proposal.edits?.contains { $0.after.contains("example.com/lint/src/helpers") } == true)
        let edited = target.appending(path: "run1.go")
        try "package src\nfunc Run1() int { return 100 }\n".write(to: edited, atomically: true, encoding: .utf8)
        do {
            try await runner.applySplit(root: root.path, path: "src", limit: 3, revision: proposal.revision)
            XCTFail("The runner accepted a stale proposal")
        } catch is LintRunnerError { }
        XCTAssertTrue(try String(contentsOf: edited, encoding: .utf8).contains("100"))
        let fresh = try await runner.previewSplit(root: root.path, path: "src", limit: 3)
        try await runner.applySplit(root: root.path, path: "src", limit: 3, revision: fresh.revision)
        XCTAssertTrue(try String(contentsOf: target.appending(path: "helpers/run1.go"), encoding: .utf8).contains("100"))
    }
}
