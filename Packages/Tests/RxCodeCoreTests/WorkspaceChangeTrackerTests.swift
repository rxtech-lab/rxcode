import Foundation
import Testing
@testable import RxCodeCore

@Suite("Workspace shell change tracking & attribution")
struct WorkspaceChangeTrackerTests {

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

    // MARK: - Real Git Workspace Integration Tests

    #if os(macOS)
    @Test("Tool results arriving during registration never claim the checkout or ignored build products")
    func resultsShareInitialWorkspaceScan() async throws {
        let repo = try makeTemporaryGitRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        try runShell("""
        set -e
        mkdir build
        printf 'build/\\n' > .gitignore
        printf original > tracked
        printf source > build/tracked
        git add .gitignore tracked
        git add -f build/tracked
        git -c commit.gpgsign=false commit -m seed
        printf dirty > tracked
        printf existing > untracked
        printf ignored > build/output
        """, cwd: repo.path)
        let root = repo.resolvingSymlinksInPath().standardizedFileURL.path
        let tracker = WorkspaceChangeTracker(preferredRootPath: repo.path, canonicalRootPath: root)
        let stream = UUID()
        await withTaskGroup(of: [WorkspaceDetectedEdit].self) { group in
            group.addTask {
                await tracker.streamDidStart(streamId: stream, sessionKey: "initial", cwd: root)
                return []
            }
            for index in 0..<8 {
                group.addTask {
                    await tracker.endShellSpan(
                        streamId: stream, sessionKey: "initial", toolUseId: "early-\(index)",
                        fallbackCommand: "python3 script.py"
                    )
                }
            }
            for await edits in group { #expect(edits.isEmpty) }
        }
        #expect(await tracker.gitRepoRoot == root)
        #expect(await tracker.ledger[root + "/build/output"] == nil)
        try runShell("printf updated > build/tracked && printf changed > build/output", cwd: repo.path)
        await tracker.ingestFSEventPaths([root + "/build/output"])
        let edits = await tracker.endShellSpan(
            streamId: stream, sessionKey: "initial", toolUseId: "real", fallbackCommand: "python3 script.py"
        )
        #expect(edits.map(\.path) == [repo.appendingPathComponent("build/tracked").path])
        #expect(edits.first?.beforeContent == "source")
        await tracker.streamDidEnd(streamId: stream)

        // Reuse the same tracker after an idle edit. The next turn must seed again.
        try runShell("printf external > tracked", cwd: repo.path)
        let next = UUID()
        await tracker.streamDidStart(streamId: next, sessionKey: "next", cwd: root)
        #expect(await tracker.ledger[root + "/tracked"]?.content == "external")
        await tracker.streamDidEnd(streamId: next)
    }

    @Test("Git discovery and status failures skip attribution until a fresh baseline succeeds", arguments: ["HEAD", "index"])
    func unavailableGitBaselineRetries(metadata: String) async throws {
        let repo = try makeTemporaryGitRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        let file = repo.appendingPathComponent(".git/\(metadata)")
        let original = try? Data(contentsOf: file)
        try "broken".write(to: file, atomically: true, encoding: .utf8)
        try "existing".write(to: repo.appendingPathComponent("source"), atomically: true, encoding: .utf8)
        let root = repo.resolvingSymlinksInPath().standardizedFileURL.path
        let tracker = WorkspaceChangeTracker(preferredRootPath: repo.path, canonicalRootPath: root)
        let stream = UUID()
        await tracker.streamDidStart(streamId: stream, sessionKey: "retry", cwd: root)
        #expect(await tracker.ledger.isEmpty)
        if let original {
            try original.write(to: file)
        } else {
            try FileManager.default.removeItem(at: file)
        }
        let edits = await tracker.endShellSpan(
            streamId: stream, sessionKey: "retry", toolUseId: "first", fallbackCommand: "python3 script.py"
        )
        #expect(edits.isEmpty)
        #expect(await tracker.gitRepoRoot == root)
        #expect(await tracker.ledger[root + "/source"]?.content == "existing")
        await tracker.streamDidEnd(streamId: stream)
    }

    @Test("Completed input supersedes stale input and late empty updates preserve the command")
    func completedShellInputWins() async throws {
        let repo = try makeTemporaryGitRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        let root = repo.resolvingSymlinksInPath().standardizedFileURL.path
        let tracker = WorkspaceChangeTracker(preferredRootPath: root, canonicalRootPath: root)
        let id = UUID()
        await tracker.streamDidStart(streamId: id, sessionKey: "inspect", cwd: root)
        await tracker.upsertShellSpan(streamId: id, sessionKey: "inspect", toolUseId: "a", command: "xcodebuild")
        await tracker.upsertShellSpan(streamId: id, sessionKey: "inspect", toolUseId: "a", command: "")
        #expect(await tracker.activeSpans.values.first?.command == "xcodebuild")
        try runShell("printf external > external.swift", cwd: root)
        await tracker.ingestFSEventPaths([root + "/external.swift"])
        let edits = await tracker.endShellSpan(streamId: id, sessionKey: "inspect", toolUseId: "a", fallbackCommand: "xcodebuild -version")
        #expect(edits.isEmpty)
        await tracker.streamDidEnd(streamId: id)
    }

    @Test("Concurrent tool results wait for the Git baseline and never claim existing files")
    func concurrentResultsDuringRegistration() async throws {
        let repo = try makeTemporaryGitRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        let root = repo.resolvingSymlinksInPath().standardizedFileURL.path
        try runShell("""
        mkdir build
        printf 'build/\\n' > .gitignore
        printf 'existing' > build/cache.txt
        printf 'untracked' > dirty.swift
        """, cwd: root)
        let tracker = WorkspaceChangeTracker(preferredRootPath: root, canonicalRootPath: root)
        let id = UUID()
        async let registration: Void = tracker.streamDidStart(streamId: id, sessionKey: "startup", cwd: root)
        await withTaskGroup(of: [WorkspaceDetectedEdit].self) { group in
            for i in 0..<6 {
                group.addTask {
                    await tracker.endShellSpan(streamId: id, sessionKey: "startup", toolUseId: "call-\(i)",
                                               fallbackCommand: "python3 generate.py")
                }
            }
            for await results in group { #expect(results.isEmpty) }
        }
        await registration
        #expect(await tracker.gitRepoRoot == root)
        #expect(await tracker.ledger[root + "/build/cache.txt"] == nil)
        #expect(await tracker.ledger[root + "/dirty.swift"]?.content == "untracked")
        await tracker.streamDidEnd(streamId: id)
    }

    @Test("Broken Git metadata does not trigger a directory scan, and discovery retries")
    func brokenGitMetadata() async throws {
        let repo = try makeTemporaryGitRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        let root = repo.resolvingSymlinksInPath().standardizedFileURL.path
        try runShell("mv .git .backup && printf 'gitdir: missing' > .git && printf 'existing' > file", cwd: root)
        let tracker = WorkspaceChangeTracker(preferredRootPath: root, canonicalRootPath: root)
        let id = UUID()
        await tracker.streamDidStart(streamId: id, sessionKey: "retry", cwd: root)
        #expect(await tracker.ledger.isEmpty)
        try runShell("mv .git marker && mv .backup .git", cwd: root)
        await tracker.upsertShellSpan(streamId: id, sessionKey: "retry", toolUseId: "call", command: "touch file")
        #expect(await tracker.gitRepoRoot == root)
        #expect(await tracker.ledger[root + "/file"]?.content == "existing")
        await tracker.streamDidEnd(streamId: id)
    }

    @Test("Bounded non-Git scans skip Xcode caches and do not claim older files entering the scan")
    func boundedNonGitDiscovery() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let root = dir.resolvingSymlinksInPath().standardizedFileURL.path
        let cache = "build/SourcePackages/checkouts/library"
        try runShell("""
        mkdir -p \(cache) build/AppDerivedData/Logs
        printf 'cached' > \(cache)/Package.swift
        printf 'cached' > build/AppDerivedData/Logs/log.txt
        printf 'old' > seed
        """, cwd: root)
        let seed = dir.appendingPathComponent("seed")
        for i in 0..<WorkspaceChangeTracker.maxNonGitSeedFiles {
            try fm.linkItem(at: seed, to: dir.appendingPathComponent("file-\(i)"))
        }

        let tracker = WorkspaceChangeTracker(preferredRootPath: root, canonicalRootPath: root)
        let id = UUID()
        await tracker.streamDidStart(streamId: id, sessionKey: "folder", cwd: root)
        let keys = await tracker.ledger.keys
        #expect(keys.count == WorkspaceChangeTracker.maxNonGitSeedFiles)
        #expect(!keys.contains { $0.contains("/build/") })
        // Leave room for both a genuine new file and the old file that was past the cap.
        let removed = Set(keys.prefix(2))
        await tracker.upsertShellSpan(streamId: id, sessionKey: "folder", toolUseId: "call", command: "python3 generate.py")
        for path in removed { try fm.removeItem(atPath: path) }
        try runShell("printf 'echo hello' > build/script.sh && printf 'new' > \(cache)/Package.swift", cwd: root)
        await tracker.ingestFSEventPaths([root + "/build/script.sh", root + "/\(cache)/Package.swift"])
        let changes = await tracker.endShellSpan(streamId: id, sessionKey: "folder", toolUseId: "call")
        #expect(Set(changes.map(\.path)) == removed.union([root + "/build/script.sh"]))
        await tracker.streamDidEnd(streamId: id)
    }

    @Test("Unfinished Codex commands and patches share one scan and ignore unchanged and failed edits")
    func reconcileUnfinishedTools() async throws {
        let repo = try makeTemporaryGitRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        let tracker = WorkspaceChangeTracker(
            preferredRootPath: repo.path, canonicalRootPath: repo.resolvingSymlinksInPath().standardizedFileURL.path
        )
        let stream = UUID()
        try "dirty\n".write(to: repo.appendingPathComponent("untouched"), atomically: true, encoding: .utf8)
        try "old\n".write(to: repo.appendingPathComponent("old"), atomically: true, encoding: .utf8)
        try "before\n".write(to: repo.appendingPathComponent("edited"), atomically: true, encoding: .utf8)
        await tracker.streamDidStart(streamId: stream, sessionKey: "test", cwd: repo.path)
        let script = ToolCall(id: "script", name: "Bash", input: ["command": "python3 generate.py"])
        let patch = ToolCall(id: "patch", name: "Edit", input: ["changes": [
            ["path": "new", "kind": ["type": "add"], "diff": "new content\n"],
            ["path": "old", "kind": ["type": "delete"], "diff": "old\n"],
            ["path": "untouched", "diff": "-dirty\n+not applied"],
            ["path": "edited", "kind": ["type": "update"], "diff": "@@ -1 +1 @@\n-before\n+after\n"],
        ]])
        #expect(patch.fileChangeDiffs.map(\.kind) == [.created, .deleted, nil, .modified])
        try "after\n".write(to: repo.appendingPathComponent("edited"), atomically: true, encoding: .utf8)
        try runShell("printf 'new content\\n' > new && rm old && printf generated > generated", cwd: repo.path)
        let results = await tracker.reconcileUnfinishedTools([script, patch], streamId: stream, sessionKey: "test")
        #expect(results["patch"]?.map(\.kind) == [.modified, .created, .deleted])
        #expect(results["script"]?.map(\.chatChange.fileName) == ["generated"])
        #expect(await tracker.reconcileUnfinishedTools([script, patch], streamId: stream, sessionKey: "test").isEmpty)

        try "external".write(to: repo.appendingPathComponent("untouched"), atomically: true, encoding: .utf8)
        #expect(await tracker.reconcileUnfinishedTools([patch], streamId: stream, sessionKey: "test").isEmpty)
        var failed = patch
        failed.isError = true
        let read = ToolCall(id: "read", name: "Bash", input: ["command": "cat untouched"])
        #expect(await tracker.reconcileUnfinishedTools([read, failed], streamId: stream, sessionKey: "test").isEmpty)
        await tracker.streamDidEnd(streamId: stream)
    }

    @Test("Flushing queued filesystem events completes and makes their paths visible", .timeLimit(.minutes(1)))
    func flushDeliversPendingPaths() async throws {
        let repoURL = try makeTemporaryGitRepo()
        defer { try? FileManager.default.removeItem(at: repoURL) }
        let canonicalRoot = repoURL.resolvingSymlinksInPath().standardizedFileURL.path
        let tracker = WorkspaceChangeTracker(preferredRootPath: repoURL.path, canonicalRootPath: canonicalRoot)
        let streamId = UUID()
        await tracker.streamDidStart(streamId: streamId, sessionKey: "flush", cwd: repoURL.path)
        await tracker.upsertShellSpan(
            streamId: streamId, sessionKey: "flush", toolUseId: "write",
            command: "python3 write_files.py", cwd: repoURL.path
        )

        for round in 0..<10 {
            let file = repoURL.appendingPathComponent("event-\(round).txt")
            try "queued event \(round)\n".write(to: file, atomically: true, encoding: .utf8)
            let path = file.resolvingSymlinksInPath().standardizedFileURL.path
            // Kernel events can reach fseventsd after the first flush request.
            for _ in 0..<100 {
                await tracker.flushFSEvents()
                if await tracker.pendingEventPaths.contains(path) { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            let paths = await tracker.pendingEventPaths
            #expect(paths.contains(path))
        }
        await tracker.streamDidEnd(streamId: streamId)
    }

    @Test("WorkspaceChangeTracker detects Python/shell create, modify, delete and ignores pre-existing dirty files")
    func trackerDetectsShellCreateModifyDeleteAndIgnoresPreExistingDirty() async throws {
        let repoURL = try makeTemporaryGitRepo()
        defer { try? FileManager.default.removeItem(at: repoURL) }

        let trackedPath = repoURL.appendingPathComponent("Sources/Existing.swift").path
        let preDirtyPath = repoURL.appendingPathComponent("Sources/PreDirty.swift").path
        let createdPath = repoURL.appendingPathComponent("Sources/CreatedByScript.swift").path
        let toDeletePath = repoURL.appendingPathComponent("Sources/Legacy.swift").path

        try FileManager.default.createDirectory(
            at: repoURL.appendingPathComponent("Sources"),
            withIntermediateDirectories: true
        )
        try "struct Existing {\n    let version = 1\n}\n".write(toFile: trackedPath, atomically: true, encoding: .utf8)
        try "struct PreDirty {\n    let initial = true\n}\n".write(toFile: preDirtyPath, atomically: true, encoding: .utf8)
        try "struct Legacy {}\n".write(toFile: toDeletePath, atomically: true, encoding: .utf8)
        try runShell("git add . && git commit -m 'seed'", cwd: repoURL.path)

        // Dirty `PreDirty.swift` and create an untracked file BEFORE the tracker/turn starts.
        try "struct PreDirty {\n    let initial = false\n}\n".write(toFile: preDirtyPath, atomically: true, encoding: .utf8)
        try "untracked scratch\n".write(
            toFile: repoURL.appendingPathComponent("Sources/UntrackedBeforeTurn.txt").path,
            atomically: true,
            encoding: .utf8
        )

        let canonicalRoot = repoURL.resolvingSymlinksInPath().standardizedFileURL.path
        let tracker = WorkspaceChangeTracker(preferredRootPath: repoURL.path, canonicalRootPath: canonicalRoot)
        let streamId = UUID()
        await tracker.streamDidStart(streamId: streamId, sessionKey: "session-1", cwd: repoURL.path)

        // 1. Python script creates a new file and modifies Existing.swift (zero stdout).
        let pyCmd = """
        python3 -c "
        from pathlib import Path
        Path('Sources/CreatedByScript.swift').write_text('struct CreatedByScript {}\\n')
        p = Path('Sources/Existing.swift')
        p.write_text(p.read_text().replace('version = 1', 'version = 2'))
        "
        """
        await tracker.upsertShellSpan(
            streamId: streamId,
            sessionKey: "session-1",
            toolUseId: "bash-1",
            command: pyCmd,
            cwd: repoURL.path
        )
        try runShell(pyCmd, cwd: repoURL.path)
        let firstEdits = await tracker.endShellSpan(
            streamId: streamId,
            sessionKey: "session-1",
            toolUseId: "bash-1",
            fallbackCommand: pyCmd,
            cwd: repoURL.path
        )

        let firstPaths = Set(firstEdits.map { URL(fileURLWithPath: $0.path).lastPathComponent })
        #expect(firstPaths == ["CreatedByScript.swift", "Existing.swift"])
        #expect(!firstPaths.contains("PreDirty.swift"))
        #expect(!firstPaths.contains("UntrackedBeforeTurn.txt"))

        let createdEdit = try #require(firstEdits.first { $0.path.hasSuffix("CreatedByScript.swift") })
        #expect(createdEdit.kind == .created)
        #expect(createdEdit.beforeContent == nil)
        #expect(createdEdit.chatChange.addedLines == 1)

        let modifiedEdit = try #require(firstEdits.first { $0.path.hasSuffix("Existing.swift") })
        #expect(modifiedEdit.kind == .modified)
        #expect(modifiedEdit.chatChange.addedLines == 1)
        #expect(modifiedEdit.chatChange.removedLines == 1)
        #expect(modifiedEdit.chatChange.diff.contains("+    let version = 2"))

        // 2. Shell `rm` deletes `Legacy.swift`.
        let rmCmd = "rm Sources/Legacy.swift"
        await tracker.upsertShellSpan(
            streamId: streamId,
            sessionKey: "session-1",
            toolUseId: "bash-2",
            command: rmCmd,
            cwd: repoURL.path
        )
        try runShell(rmCmd, cwd: repoURL.path)
        let secondEdits = await tracker.endShellSpan(
            streamId: streamId,
            sessionKey: "session-1",
            toolUseId: "bash-2",
            fallbackCommand: rmCmd,
            cwd: repoURL.path
        )

        #expect(secondEdits.count == 1)
        #expect(secondEdits.first?.kind == .deleted)
        #expect(secondEdits.first?.path.hasSuffix("Legacy.swift") == true)
        #expect(secondEdits.first?.afterContent == nil)
        _ = createdPath

        await tracker.streamDidEnd(streamId: streamId)
    }

    @Test("Shell diffs follow current Git ignore rules for files already seen in the turn")
    func shellDiffsFollowCurrentGitIgnoreRules() async throws {
        let repoURL = try makeTemporaryGitRepo()
        defer { try? FileManager.default.removeItem(at: repoURL) }

        try runShell("""
        set -e
        mkdir Exports
        printf '%s\\n' '*.generated' > .gitignore
        printf '%s\\n' '!scratch.generated' > Exports/.gitignore
        printf 'tracked baseline\\n' > Exports/tracked.generated
        printf 'tracked baseline\\n' > Exports/removed.generated
        printf 'tracked baseline\\n' > Exports/kept-on-disk.generated
        git add .gitignore Exports/.gitignore
        git add -f Exports/tracked.generated Exports/removed.generated Exports/kept-on-disk.generated
        git -c commit.gpgsign=false commit -m 'seed ignore rules'
        """, cwd: repoURL.path)

        let canonicalRoot = repoURL.resolvingSymlinksInPath().standardizedFileURL.path
        let tracker = WorkspaceChangeTracker(preferredRootPath: repoURL.path, canonicalRootPath: canonicalRoot)
        let streamID = UUID()
        await tracker.streamDidStart(streamId: streamID, sessionKey: "ignore", cwd: repoURL.path)

        let firstCommand = """
        printf 'visible initially\\n' > Exports/scratch.generated
        printf 'ignored initially\\n' > Exports/keep.generated
        ln -s keep.generated Exports/keep-link.txt
        """
        await tracker.upsertShellSpan(streamId: streamID, sessionKey: "ignore", toolUseId: "first", command: firstCommand)
        try runShell(firstCommand, cwd: repoURL.path)
        // Git status omits this path. Queue its filesystem event explicitly.
        await tracker.ingestFSEventPaths([canonicalRoot + "/Exports/keep.generated"])
        let firstEdits = await tracker.endShellSpan(streamId: streamID, sessionKey: "ignore", toolUseId: "first")
        #expect(firstEdits.map { URL(fileURLWithPath: $0.path).lastPathComponent } == ["scratch.generated"])

        let secondCommand = """
        set -e
        printf '%s\\n' '!keep.generated' > Exports/.gitignore
        printf 'ignored now\\n' > Exports/scratch.generated
        printf 'visible now\\n' > Exports/keep.generated
        printf 'tracked edit\\n' > Exports/tracked.generated
        git rm Exports/removed.generated
        git rm --cached Exports/kept-on-disk.generated
        printf 'ignored after untracking\\n' > Exports/kept-on-disk.generated
        """
        await tracker.upsertShellSpan(streamId: streamID, sessionKey: "ignore", toolUseId: "second", command: secondCommand)
        try runShell(secondCommand, cwd: repoURL.path)
        await tracker.ingestFSEventPaths([canonicalRoot + "/Exports/kept-on-disk.generated"])
        let secondEdits = await tracker.endShellSpan(streamId: streamID, sessionKey: "ignore", toolUseId: "second")
        #expect(Set(secondEdits.map { URL(fileURLWithPath: $0.path).lastPathComponent }) == [
            ".gitignore", "keep.generated", "removed.generated", "tracked.generated",
        ])
        #expect(secondEdits.first { $0.path.hasSuffix("/removed.generated") }?.kind == .deleted)
        await tracker.streamDidEnd(streamId: streamID)
    }

    @Test("Delayed upsertShellSpan after endShellSpan does not create zombie span that steals later Codex script edits")
    func delayedUpsertAfterEndDoesNotCreateZombieSpan() async throws {
        let repoURL = try makeTemporaryGitRepo()
        defer { try? FileManager.default.removeItem(at: repoURL) }

        try FileManager.default.createDirectory(
            at: repoURL.appendingPathComponent("src/maps"),
            withIntermediateDirectories: true
        )
        let mapPath = repoURL.appendingPathComponent("src/maps/studio.ts").path
        try "export const stations = 1\n".write(toFile: mapPath, atomically: true, encoding: .utf8)
        try runShell("git add . && git commit -m 'init maps'", cwd: repoURL.path)

        let canonicalRoot = repoURL.resolvingSymlinksInPath().standardizedFileURL.path
        let tracker = WorkspaceChangeTracker(preferredRootPath: repoURL.path, canonicalRootPath: canonicalRoot)
        let streamId = UUID()
        await tracker.streamDidStart(streamId: streamId, sessionKey: "codex-session", cwd: repoURL.path)

        // Simulate fast `exec-1` where `endShellSpan` finishes BEFORE the async `upsertShellSpan` Task lands,
        // and where `exec-1` mentioned `studio.ts` in its command tokens.
        let fastCmd = "python3 -c \"print('inspect src/maps/studio.ts')\""
        _ = await tracker.endShellSpan(
            streamId: streamId,
            sessionKey: "codex-session",
            toolUseId: "exec-1",
            fallbackCommand: fastCmd,
            cwd: repoURL.path
        )
        // Late `upsertShellSpan` for already-completed `exec-1` MUST be ignored!
        await tracker.upsertShellSpan(
            streamId: streamId,
            sessionKey: "codex-session",
            toolUseId: "exec-1",
            command: fastCmd,
            cwd: repoURL.path
        )

        // Now `exec-2` runs an opaque script (without `studio.ts` in the CLI string, only inside a helper script)
        // that updates `src/maps/studio.ts`. Without `completedSpanKeys`, zombie `exec-1` would outscore `exec-2`
        // on token match and swallow the edit!
        let scriptFile = repoURL.appendingPathComponent("scripts_update.py")
        try """
        from pathlib import Path
        Path('src/maps/studio.ts').write_text('export const stations = 29\\n')
        """.write(to: scriptFile, atomically: true, encoding: .utf8)
        try runShell("git add scripts_update.py && git commit -m 'add helper'", cwd: repoURL.path)

        let exec2Cmd = ShellCommandClassifier.unwrapShellCommand("/bin/zsh -lc \"python3 scripts_update.py\"")
        await tracker.upsertShellSpan(
            streamId: streamId,
            sessionKey: "codex-session",
            toolUseId: "exec-2",
            command: exec2Cmd,
            cwd: repoURL.path,
            extraScriptPath: "scripts_update.py"
        )
        try runShell("python3 scripts_update.py", cwd: repoURL.path)
        let edits = await tracker.endShellSpan(
            streamId: streamId,
            sessionKey: "codex-session",
            toolUseId: "exec-2",
            fallbackCommand: exec2Cmd,
            cwd: repoURL.path,
            extraScriptPath: "scripts_update.py"
        )

        #expect(edits.count == 1)
        #expect(edits.first?.path.hasSuffix("src/maps/studio.ts") == true)
        #expect(edits.first?.kind == .modified)
        #expect(edits.first?.chatChange.diff.contains("+export const stations = 29") == true)

        await tracker.streamDidEnd(streamId: streamId)
    }

    @Test("Concurrent threads running overlapping scripts in the same repo receive only their own file deltas")
    func concurrentOverlappingThreadsIsolatedWithoutBlocking() async throws {
        let repoURL = try makeTemporaryGitRepo()
        defer { try? FileManager.default.removeItem(at: repoURL) }

        try FileManager.default.createDirectory(
            at: repoURL.appendingPathComponent("Sources"),
            withIntermediateDirectories: true
        )
        let alphaPath = repoURL.appendingPathComponent("Sources/AlphaService.swift").path
        let betaPath = repoURL.appendingPathComponent("Sources/BetaService.swift").path
        try "struct AlphaService {\n    let count = 0\n}\n".write(toFile: alphaPath, atomically: true, encoding: .utf8)
        try "struct BetaService {\n    let count = 0\n}\n".write(toFile: betaPath, atomically: true, encoding: .utf8)
        try runShell("git add . && git commit -m 'init concurrent'", cwd: repoURL.path)

        let canonicalRoot = repoURL.resolvingSymlinksInPath().standardizedFileURL.path
        let tracker = WorkspaceChangeTracker(preferredRootPath: repoURL.path, canonicalRootPath: canonicalRoot)

        let streamA = UUID()
        let streamB = UUID()
        await tracker.streamDidStart(streamId: streamA, sessionKey: "thread-A", cwd: repoURL.path)
        await tracker.streamDidStart(streamId: streamB, sessionKey: "thread-B", cwd: repoURL.path)

        let cmdA = "python3 -c \"from pathlib import Path; Path('Sources/AlphaService.swift').write_text('struct AlphaService {\\n    let count = 42\\n}\\n')\""
        let cmdB = "python3 -c \"from pathlib import Path; Path('Sources/BetaService.swift').write_text('struct BetaService {\\n    let count = 99\\n}\\n')\""

        // Both spans are active concurrently in the same workspace!
        await tracker.upsertShellSpan(streamId: streamA, sessionKey: "thread-A", toolUseId: "call-A", command: cmdA, cwd: repoURL.path)
        await tracker.upsertShellSpan(streamId: streamB, sessionKey: "thread-B", toolUseId: "call-B", command: cmdB, cwd: repoURL.path)

        // Both scripts mutate their files before EITHER span completes!
        try runShell(cmdA, cwd: repoURL.path)
        try runShell(cmdB, cwd: repoURL.path)

        // Thread B finishes FIRST while Thread A is still active -> Thread B must ONLY get BetaService.swift,
        // and must NOT steal or advance the ledger for AlphaService.swift!
        let editsB = await tracker.endShellSpan(
            streamId: streamB,
            sessionKey: "thread-B",
            toolUseId: "call-B",
            fallbackCommand: cmdB,
            cwd: repoURL.path
        )
        #expect(editsB.map { URL(fileURLWithPath: $0.path).lastPathComponent } == ["BetaService.swift"])
        #expect(editsB.first?.chatChange.isAmbiguous == false)

        // Thread A finishes SECOND -> Thread A still receives its full AlphaService.swift delta!
        let editsA = await tracker.endShellSpan(
            streamId: streamA,
            sessionKey: "thread-A",
            toolUseId: "call-A",
            fallbackCommand: cmdA,
            cwd: repoURL.path
        )
        #expect(editsA.map { URL(fileURLWithPath: $0.path).lastPathComponent } == ["AlphaService.swift"])
        #expect(editsA.first?.chatChange.isAmbiguous == false)
        #expect(editsA.first?.chatChange.diff.contains("+    let count = 42") == true)

        // Simultaneous results must retain both candidates while Git suspends the actor.
        await tracker.upsertShellSpan(streamId: streamA, sessionKey: "thread-A", toolUseId: "next-A", command: cmdA)
        await tracker.upsertShellSpan(streamId: streamB, sessionKey: "thread-B", toolUseId: "next-B", command: cmdB)
        try "updated A".write(toFile: alphaPath, atomically: true, encoding: .utf8)
        try "updated B".write(toFile: betaPath, atomically: true, encoding: .utf8)
        async let nextA = tracker.endShellSpan(streamId: streamA, sessionKey: "thread-A", toolUseId: "next-A")
        async let nextB = tracker.endShellSpan(streamId: streamB, sessionKey: "thread-B", toolUseId: "next-B")
        let (resultsA, resultsB) = await (nextA, nextB)
        #expect(resultsA.map(\.afterContent) == ["updated A"])
        #expect(resultsB.map(\.afterContent) == ["updated B"])

        await tracker.streamDidEnd(streamId: streamA)
        await tracker.streamDidEnd(streamId: streamB)
    }

    @Test("Structured Edit updates ledger so subsequent Bash only records incremental delta")
    func structuredEditAdvancesLedgerBeforeSubsequentBash() async throws {
        let repoURL = try makeTemporaryGitRepo()
        defer { try? FileManager.default.removeItem(at: repoURL) }

        let filePath = repoURL.appendingPathComponent("Config.swift").path
        try "let a = 1\nlet b = 2\n".write(toFile: filePath, atomically: true, encoding: .utf8)
        try runShell("git add . && git commit -m 'init config'", cwd: repoURL.path)

        let canonicalRoot = repoURL.resolvingSymlinksInPath().standardizedFileURL.path
        let tracker = WorkspaceChangeTracker(preferredRootPath: repoURL.path, canonicalRootPath: canonicalRoot)
        let streamId = UUID()
        await tracker.streamDidStart(streamId: streamId, sessionKey: "thread-1", cwd: repoURL.path)

        // Simulate structured `Edit` changing `a = 1` -> `a = 10`.
        let afterStructured = "let a = 10\nlet b = 2\n"
        try afterStructured.write(toFile: filePath, atomically: true, encoding: .utf8)
        await tracker.recordStructuredEdit(path: filePath, modifiedContent: afterStructured)

        // Subsequent `Bash` changes `b = 2` -> `b = 20`.
        let bashCmd = "python3 -c \"from pathlib import Path; Path('Config.swift').write_text('let a = 10\\nlet b = 20\\n')\""
        await tracker.upsertShellSpan(streamId: streamId, sessionKey: "thread-1", toolUseId: "bash-inc", command: bashCmd, cwd: repoURL.path)
        try runShell(bashCmd, cwd: repoURL.path)
        let bashEdits = await tracker.endShellSpan(streamId: streamId, sessionKey: "thread-1", toolUseId: "bash-inc", fallbackCommand: bashCmd, cwd: repoURL.path)

        let edit = try #require(bashEdits.first)
        #expect(edit.beforeContent == afterStructured)
        #expect(edit.chatChange.addedLines == 1)
        #expect(edit.chatChange.removedLines == 1)
        #expect(edit.chatChange.diff.contains("+let b = 20"))
        #expect(!edit.chatChange.diff.contains("-let a = 1"))

        await tracker.streamDidEnd(streamId: streamId)
    }

    // MARK: - Helpers

    private func makeTemporaryGitRepo() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rxcode-wct-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try runShell("git init -q && git config user.email 'test@rxcode.local' && git config user.name 'RxCode Test'", cwd: dir.path)
        return dir
    }

    private func runShell(_ command: String, cwd: String) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = ["-lc", command]
        proc.currentDirectoryURL = URL(fileURLWithPath: cwd)
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            throw NSError(domain: "WorkspaceChangeTrackerTests", code: Int(proc.terminationStatus))
        }
    }
    #endif
}
