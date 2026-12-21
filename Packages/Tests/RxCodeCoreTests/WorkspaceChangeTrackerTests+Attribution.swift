import Foundation
import Testing
@testable import RxCodeCore

extension WorkspaceChangeTrackerTests {
    // MARK: - SnapshotDiffExtractor

    @Test("SnapshotDiffExtractor extracts created, modified, deleted, and no-op diffs")
    func snapshotDiffExtractorCoversAllKinds() throws {
        #expect(SnapshotDiffExtractor.extract(before: nil, after: nil) == nil)
        #expect(SnapshotDiffExtractor.extract(before: "same\n", after: "same\n") == nil)

        let created = try #require(SnapshotDiffExtractor.extract(before: nil, after: "alpha\nbeta\n"))
        #expect(created.kind == .created)
        #expect(created.addedLines == 2)
        #expect(created.removedLines == 0)
        #expect(created.unifiedDiff.contains("+alpha"))
        #expect(created.editHunks == [PreviewFile.EditHunk(oldString: "", newString: "alpha\nbeta")])

        let modified = try #require(SnapshotDiffExtractor.extract(
            before: "line1\nline2\nline3\nline4\n",
            after: "line1\nLINE_TWO\nline3\nline4\n"
        ))
        #expect(modified.kind == .modified)
        #expect(modified.addedLines == 1)
        #expect(modified.removedLines == 1)
        #expect(modified.unifiedDiff.contains("-line2"))
        #expect(modified.unifiedDiff.contains("+LINE_TWO"))
        #expect(!modified.editHunks.isEmpty)

        let deleted = try #require(SnapshotDiffExtractor.extract(before: "gone1\ngone2\n", after: nil))
        #expect(deleted.kind == .deleted)
        #expect(deleted.addedLines == 0)
        #expect(deleted.removedLines == 2)
        #expect(deleted.unifiedDiff.contains("-gone1"))
        #expect(deleted.editHunks == [PreviewFile.EditHunk(oldString: "gone1\ngone2", newString: "")])
    }

    // MARK: - ShellCommandClassifier

    @Test("ShellCommandClassifier distinguishes read-only, build/test, and mutating commands")
    func shellCommandClassifierDisposition() {
        #expect(ShellCommandClassifier.classify("ls -la Sources") == .readOnly)
        #expect(ShellCommandClassifier.classify("rg -n WorkspaceChangeTracker Packages/") == .readOnly)
        #expect(ShellCommandClassifier.classify("git status --short && git diff HEAD") == .readOnly)
        #expect(ShellCommandClassifier.classify("git rev-list --count HEAD") == .readOnly)
        let inspect = "/bin/zsh -lc 'rg --files | tail; pwd; git status --short; ls; uname -m; xcodebuild -version; rg a; rg b; ls | head'"
        #expect(ShellCommandClassifier.classify(inspect) == .readOnly)
        #expect(ShellCommandClassifier.classify("xcodebuild -version 2>&1 | head") == .readOnly)
        #expect(ShellCommandClassifier.classify("ls 2>&1 && touch output") == .mutatingOrUnknown)
        #expect(ShellCommandClassifier.classify("ls >&1.log") == .mutatingOrUnknown)
        #expect(ShellCommandClassifier.classify("xcodebuild -version && xcodebuild build 2>&1") == .buildOrTest)

        #expect(ShellCommandClassifier.classify("swift test --package-path Packages") == .buildOrTest)
        #expect(ShellCommandClassifier.classify("xcodebuild -scheme RxCode build") == .buildOrTest)
        #expect(ShellCommandClassifier.classify("pytest tests/unit") == .buildOrTest)

        #expect(ShellCommandClassifier.classify("python3 -c \"open('Sources/Foo.swift','w').write('x')\"") == .mutatingOrUnknown)
        #expect(ShellCommandClassifier.classify("sed -i '' 's/old/new/g' Sources/App.swift") == .mutatingOrUnknown)
        #expect(ShellCommandClassifier.classify("cat Sources/A.swift > Sources/B.swift") == .mutatingOrUnknown)
        #expect(ShellCommandClassifier.classify("rm -f Sources/Obsolete.swift") == .mutatingOrUnknown)
    }

    @Test("ShellCommandClassifier unwraps Codex login-shell wrappers and preserves POSIX escaping")
    func shellCommandClassifierUnwrapsCodexShellWrappers() {
        let readOnlyWrapped = "/bin/zsh -lc 'git diff --check && git status --short'"
        #expect(ShellCommandClassifier.unwrapShellCommand(readOnlyWrapped) == "git diff --check && git status --short")
        #expect(ShellCommandClassifier.classify(readOnlyWrapped) == .readOnly)

        let catWrapped = "/bin/zsh -lc \"sed -n '1,40p' \\\"Sources/MapStudio.ts\\\"\""
        #expect(ShellCommandClassifier.unwrapShellCommand(catWrapped) == "sed -n '1,40p' \"Sources/MapStudio.ts\"")
        #expect(ShellCommandClassifier.classify(catWrapped) == .readOnly)

        let buildWrapped = "/bin/zsh -lc 'npm test'"
        #expect(ShellCommandClassifier.classify(buildWrapped) == .buildOrTest)

        let heredocWrapped = """
        /bin/zsh -lc "python3 - <<'PY'
        from pathlib import Path
        Path('src/maps/yamanote.ts').write_text('export const lines = []\\n')
        PY"
        """
        #expect(ShellCommandClassifier.classify(heredocWrapped) == .mutatingOrUnknown)
        let tokens = ShellCommandClassifier.extractCandidatePathTokens(from: heredocWrapped)
        #expect(tokens.contains("src/maps/yamanote.ts"))
        #expect(tokens.contains("yamanote.ts"))

        let wrappedScriptCall = "/bin/zsh -lc \"python3 tests/tools/import-yamanote.py --out src/maps/yamanote.json\""
        let refs = ShellCommandClassifier.extractReferencedScriptPaths(from: wrappedScriptCall, cwd: "/repo")
        #expect(refs.contains("/repo/tests/tools/import-yamanote.py"))
    }

    @Test("ShellCommandClassifier extracts file tokens from inline commands and referenced scripts")
    func shellCommandClassifierExtractsCandidateTokens() {
        let cmd = "python3 /tmp/refactor_job.py --dry-run=false"
        let scriptRefs = ShellCommandClassifier.extractReferencedScriptPaths(from: cmd, cwd: "/repo")
        #expect(scriptRefs.contains("/tmp/refactor_job.py"))

        let scriptBody = """
        from pathlib import Path
        target = Path("Packages/Sources/Feature/WidgetService.swift")
        target.write_text("struct WidgetService {}\\n")
        """
        let tokens = ShellCommandClassifier.extractCandidatePathTokens(
            from: cmd,
            extraScriptContents: [scriptBody]
        )
        #expect(tokens.contains("packages/sources/feature/widgetservice.swift"))
        #expect(tokens.contains("feature/widgetservice.swift"))
        #expect(tokens.contains("widgetservice.swift"))
        #expect(tokens.contains("widgetservice"))
    }

    // MARK: - WorkspaceChangeAttribution

    @Test("WorkspaceChangeAttribution resolves concurrent spans via tokens, FD proof, and read-only rejection")
    func attributionResolvesConcurrentSpans() throws {
        let streamA = UUID()
        let streamB = UUID()
        let now = Date()

        let spanA = ActiveShellSpan(
            sessionKey: "thread-A",
            streamId: streamA,
            toolUseId: "tool-A",
            command: "python3 -c \"open('Sources/Alpha.swift', 'w').write('a')\"",
            cwd: "/repo",
            disposition: .mutatingOrUnknown,
            startedAt: now,
            candidateTokens: ShellCommandClassifier.extractCandidatePathTokens(
                from: "python3 -c \"open('Sources/Alpha.swift', 'w').write('a')\""
            )
        )
        let spanB = ActiveShellSpan(
            sessionKey: "thread-B",
            streamId: streamB,
            toolUseId: "tool-B",
            command: "node -e \"fs.writeFileSync('Sources/Beta.swift', 'b')\"",
            cwd: "/repo",
            disposition: .mutatingOrUnknown,
            startedAt: now,
            candidateTokens: ShellCommandClassifier.extractCandidatePathTokens(
                from: "node -e \"fs.writeFileSync('Sources/Beta.swift', 'b')\""
            )
        )

        let resolvedAlpha = try #require(WorkspaceChangeAttribution.resolve(
            filePath: "/repo/Sources/Alpha.swift",
            rootPath: "/repo",
            candidates: [spanA, spanB]
        ))
        #expect(resolvedAlpha.winningSpan.sessionKey == "thread-A")
        #expect(!resolvedAlpha.isAmbiguous)

        let resolvedBeta = try #require(WorkspaceChangeAttribution.resolve(
            filePath: "/repo/Sources/Beta.swift",
            rootPath: "/repo",
            candidates: [spanA, spanB]
        ))
        #expect(resolvedBeta.winningSpan.sessionKey == "thread-B")
        #expect(!resolvedBeta.isAmbiguous)

        // Kernel open-writable-FD proof overrides everything deterministically.
        let fdOverride = try #require(WorkspaceChangeAttribution.resolve(
            filePath: "/repo/Sources/Unmentioned.swift",
            rootPath: "/repo",
            candidates: [spanA, spanB],
            writerStreamIds: [streamB]
        ))
        #expect(fdOverride.winningSpan.sessionKey == "thread-B")
        #expect(!fdOverride.isAmbiguous)

        // Read-only span without FD write proof never claims external user edits.
        let readOnlySpan = ActiveShellSpan(
            sessionKey: "thread-RO",
            streamId: UUID(),
            toolUseId: "tool-RO",
            command: "rg -n Pattern Sources/",
            cwd: "/repo",
            disposition: .readOnly,
            startedAt: now
        )
        #expect(WorkspaceChangeAttribution.resolve(
            filePath: "/repo/Sources/UserSavedInXcode.swift",
            rootPath: "/repo",
            candidates: [readOnlySpan]
        ) == nil)

        // Exact tie across two distinct sessions marks `isAmbiguous == true`.
        let opaqueA = ActiveShellSpan(
            spanId: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            sessionKey: "s1",
            streamId: streamA,
            toolUseId: "u1",
            command: "make generate",
            cwd: "/repo",
            disposition: .mutatingOrUnknown,
            startedAt: now,
            endedAt: now.addingTimeInterval(1.0)
        )
        let opaqueB = ActiveShellSpan(
            spanId: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
            sessionKey: "s2",
            streamId: streamB,
            toolUseId: "u2",
            command: "make generate",
            cwd: "/repo",
            disposition: .mutatingOrUnknown,
            startedAt: now,
            endedAt: now.addingTimeInterval(1.0)
        )
        let tied = try #require(WorkspaceChangeAttribution.resolve(
            filePath: "/repo/Sources/Generated.swift",
            rootPath: "/repo",
            candidates: [opaqueA, opaqueB]
        ))
        #expect(tied.isAmbiguous)
    }

    // MARK: - ToolCall & ChatMessage Helpers

    @Test("ToolCall round-trips detected shell changes and strips internal keys from displayInput")
    func toolCallDetectedChangesRoundTripAndDisplayInput() {
        var call = ToolCall(
            id: "exec-1",
            name: "exec_command",
            input: [
                "cmd": .array([.string("bash"), .string("-lc"), .string("python3 patch.py")]),
                ToolCall.acpKindInputKey: .string("execute"),
            ]
        )
        #expect(call.isShellExecutionTool)
        #expect(call.shellCommandString == "python3 patch.py")

        let change = DetectedShellFileChange(
            path: "/repo/Sources/Item.swift",
            kind: .modified,
            addedLines: 3,
            removedLines: 1,
            diff: "@@ -1,2 +1,4 @@\n-let x = 1\n+let x = 2\n+let y = 3\n+let z = 4",
            isAmbiguous: true
        )
        call.setDetectedShellFileChanges([change])
        #expect(call.detectedShellFileChanges == [change])
        #expect(call.displayInput[ToolCall.detectedFileChangesInputKey] == nil)
        #expect(call.displayInput[ToolCall.acpKindInputKey] == nil)
        #expect(call.displayInput["cmd"] != nil)

        // Empty-stdout shell command must NOT be pruned from ChatMessage.blocks!
        var message = ChatMessage(role: .assistant, blocks: [.toolCall(call)])
        message.setToolResult(id: "exec-1", result: "", isError: false)
        let retainedTools = message.blocks.compactMap(\.toolCall)
        #expect(retainedTools.count == 1)
        #expect(retainedTools.first?.result == "")
    }

    @Test("ToolCall extracts Codex commandExecution metadata, commandActions fallback, and local REPL code")
    func toolCallExtractsCodexMetadataAndLocalRepl() {
        let codexExec = ToolCall(
            id: "exec-42",
            name: "Bash",
            input: [
                "command": .string("/bin/zsh -lc \"python3 scripts/gen_maps.py\""),
                "cwd": .string("/repo/packages/web"),
                "scriptPath": .string("scripts/gen_maps.py"),
            ]
        )
        #expect(codexExec.isShellExecutionTool)
        #expect(codexExec.shellCommandString == "python3 scripts/gen_maps.py")
        #expect(codexExec.shellWorkingDirectory == "/repo/packages/web")
        #expect(codexExec.referencedScriptPath == "scripts/gen_maps.py")

        let actionsFallback = ToolCall(
            id: "exec-43",
            name: "Bash",
            input: [
                "commandActions": .array([
                    .object(["type": .string("unknown"), "command": .string("node tools/sync.mjs")])
                ])
            ]
        )
        #expect(actionsFallback.shellCommandString == "node tools/sync.mjs")

        let nodeRepl = ToolCall(
            id: "repl-1",
            name: "mcp__node_repl",
            input: [
                "arguments": .object([
                    "code": .string("fs.writeFileSync('src/index.ts', 'export {}\\n')"),
                    "cwd": .string("/repo"),
                ])
            ]
        )
        #expect(nodeRepl.isShellExecutionTool)
        #expect(nodeRepl.shellCommandString == "node -e fs.writeFileSync('src/index.ts', 'export {}\\n')")
        #expect(nodeRepl.shellWorkingDirectory == "/repo")
        #expect(ShellCommandClassifier.classify(nodeRepl.shellCommandString ?? "") == .mutatingOrUnknown)

        let cuaRepl = ToolCall(
            id: "cua-1",
            name: "mcp__codex_apps__cua_repl",
            input: ["code": .string("click(10, 20)")]
        )
        #expect(!cuaRepl.isShellExecutionTool)
    }
}
