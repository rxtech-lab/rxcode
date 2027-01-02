import XCTest
import SwiftData
import RxCodeCore
@testable import RxCode

/// Launch reads the sidebar's indexes through `ThreadStoreReader`, which opens
/// its own `ModelContext` off the main thread. These pin the background answers
/// to the main-actor `ThreadStore` ones, so moving the work never silently
/// changes what the sidebar shows — and pin the "off the main thread" part
/// itself, which is the whole point of the type.
@MainActor
final class ThreadStoreReaderTests: XCTestCase {

    // `ThreadStore` is `@MainActor`, so its synthesized deinit hops executors via
    // the Swift concurrency runtime — which double-frees when a local store
    // deallocates at a test's return. Retain every store for the test process so
    // that deinit never runs mid-run (see `ThreadStoreSidebarIndexTests`).
    private static var retainedStores: [ThreadStore] = []
    private func makeStore() -> ThreadStore {
        let store = ThreadStore.inMemory()
        Self.retainedStores.append(store)
        return store
    }

    private func summary(_ id: String, projectId: UUID, title: String) -> ChatSession.Summary {
        ChatSession.Summary(
            id: id,
            projectId: projectId,
            title: title,
            createdAt: Date(timeIntervalSince1970: 1_000),
            updatedAt: Date(timeIntervalSince1970: 2_000),
            isPinned: false
        )
    }

    func testWorkspaceStorageLockExcludesOnlyTheSameDirectoryAndReleasesOnClose() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let inherited = try withExtendedLifetime(WorkspaceStorageLock(directory: root)) { lock in
            XCTAssertThrowsError(try WorkspaceStorageLock(directory: root)) { error in
                XCTAssertEqual((error as? POSIXError)?.code, .EAGAIN)
            }
            XCTAssertNoThrow(try WorkspaceStorageLock(directory: root.appendingPathComponent("isolated")))
            // Model a descriptor inherited by a child that has not yet called exec.
            return fcntl(lock.descriptor, F_DUPFD_CLOEXEC, 0)
        }
        guard inherited >= 0 else { return XCTFail("Could not duplicate the lock descriptor") }
        defer { close(inherited) }
        XCTAssertNoThrow(try WorkspaceStorageLock(directory: root))
    }

    // MARK: - Off-main execution

    /// The reader is built on the main actor in the app (`AppState.init`), so
    /// build it that way here too: the guarantee has to come from how the reads
    /// run, not from where the reader was created.
    func testFetchesRunOffTheMainThreadEvenThoughTheReaderIsMadeOnTheMainActor() async {
        XCTAssertTrue(Thread.isMainThread, "precondition: the reader is constructed on the main thread")
        let store = makeStore()
        store.upsert(summary("session", projectId: UUID(), title: "Thread"))
        let reader = ThreadStoreReader(container: store.container)

        // `read` is the single entry point every loader on the type goes
        // through, so this covers all of them. Fetch inside it as well, to pin
        // that it is the SwiftData work — not just the hop — that lands here.
        let (wasMainThread, threadCount) = await reader.read { context -> (Bool, Int) in
            let rows = (try? context.fetch(FetchDescriptor<ChatThread>())) ?? []
            return (Thread.isMainThread, rows.count)
        }

        XCTAssertFalse(wasMainThread, "ThreadStoreReader fetches must not run on the main thread")
        XCTAssertEqual(threadCount, 1)
    }

    func testCheckpointAppendsOnlyChangesAndSurvivesATornWrite() async throws {
        let root = makeStore().storageRootURL
        let checkpoint = TurnCheckpoint(journalID: UUID(), sessionID: "test", origin: .codexAppServer, prefixCount: 0, lastSavedID: nil)
        let writer = TurnCheckpoint.Writer(checkpoint, root: root)
        let url = checkpoint.url(in: root)
        defer { try? FileManager.default.removeItem(at: root) }
        var messages = [ChatMessage(role: .user, content: "Run build"), ChatMessage(role: .assistant, content: "Checking")]
        messages[1].appendToolCall(ToolCall(id: "build", name: "Bash", result: String(repeating: "build output\n", count: 80_000)))
        let legacy = try JSONEncoder().encode(messages)
        XCTAssertEqual(try TurnCheckpoint.legacyMessages(legacy), messages)
        try await writer.append(messages, revision: 1)
        let first = try Data(contentsOf: url)
        XCTAssertLessThan(first.count, legacy.count / 10)
        try await writer.append(messages, revision: 2)
        XCTAssertEqual(try Data(contentsOf: url), first)
        messages.append(ChatMessage(role: .assistant, content: "Done"))
        try await writer.append(messages, revision: 4)
        try await writer.append([], revision: 3)
        let updated = try Data(contentsOf: url)
        XCTAssertTrue(updated.starts(with: first))
        XCTAssertLessThan(updated.count - first.count, 1024)
        XCTAssertEqual(try checkpoint.readTail(in: root), messages)
        try updated.dropLast(3).write(to: url)
        XCTAssertEqual(try checkpoint.readTail(in: root), Array(messages.prefix(2)))
    }

    // MARK: - Parity with ThreadStore

    func testSearchUpdatesOneThreadWithoutReloadingTheIndex() async throws {
        let store = makeStore()
        let reader = ThreadStoreReader(container: store.container)
        let service = ThreadSearchService()
        await service.start(threadStore: store, reader: reader)
        var session = ChatSession(id: "index", projectId: UUID(), title: "Search saved conversations",
                                  messages: [ChatMessage(role: .user, content: "Find the build error")])
        store.upsert(session.summary)
        await service.indexThread(session)
        let first = try await reader.embeddingCounts()
        XCTAssertEqual(first["index"], 2)
        session.title = "Fix the compiler error"
        session.messages = []
        await service.indexThread(session)
        let snippets = try await reader.scanEmbeddings(initial: [String]()) { $0.append($1.text) }
        XCTAssertEqual(snippets, [session.title])
        store.delete(id: session.id)
        await service.indexThread(session)
        XCTAssertTrue(store.loadAllEmbeddingChunks().isEmpty)
    }

    func testSearchReadsLiveThreadsAcrossPagesAndIgnoresStaleIDsBeforeRanking() async throws {
        let store = makeStore()
        let project = UUID()
        let reader = ThreadStoreReader(container: store.container)
        let service = ThreadSearchService()
        store.upsert(summary("chat", projectId: project, title: "Chat"))
        store.upsert(summary("chat#more", projectId: project, title: "Other chat"))
        func add(_ thread: String, _ index: Int, _ weight: Float) {
            store.context.insert(ThreadEmbeddingChunk(
                id: ThreadEmbeddingChunk.makeId(threadId: thread, index: index),
                threadId: thread, projectId: project, chunkIndex: index, text: "Part \(index)",
                vector: ThreadEmbeddingChunk.encode([weight, 0]), dim: 2
            ))
        }
        for i in 0..<512 { add("chat", i, 0.1) }
        add("chat", 514, 0.8)
        add("chat#more", 10, 0.6)
        add("chat#more", 2, 0.6)
        for i in 0..<50 { add("missing-\(i)", 0, 1.0) }
        try store.context.save()
        await service.start(threadStore: store, reader: reader)
        let stats = await service.diagnosticStats()
        XCTAssertEqual(stats, .init(threadCount: 2, chunkCount: 515))
        let groups = await service.search(vector: [1, 0], limit: 2)
        XCTAssertEqual(groups.map(\.projectId), [project])
        XCTAssertEqual(groups.first?.hits.map(\.threadId), ["chat", "chat#more"])
        XCTAssertEqual(groups.first?.hits.map(\.snippet), ["Part 514", "Part 2"])

        // No restart or manual cache invalidation after a change on disk.
        store.delete(id: "chat")
        add("chat#more", 12, 0.9)
        try store.context.save()
        let updated = await service.search(vector: [1, 0], limit: 1)
        XCTAssertEqual(updated.first?.hits.first?.snippet, "Part 12")
        XCTAssertEqual(store.loadEmbeddingChunks(threadId: "chat#more").count, 3)
        store.renameId(from: "chat#more", to: "promoted")
        XCTAssertTrue(store.loadEmbeddingChunks(threadId: "chat#more").isEmpty)
        XCTAssertEqual(store.loadEmbeddingChunks(threadId: "promoted").map(\.id),
                       ["promoted#2", "promoted#10", "promoted#12"])
        store.deleteAll(projectId: project)
        XCTAssertTrue(store.loadAllEmbeddingChunks().isEmpty)
    }

    func testThreadRateLimitUsageTotalsRecordedTurnsByProviderAfterARename() async throws {
        let store = makeStore()
        let reader = ThreadStoreReader(container: store.container)
        func record(_ thread: String, _ provider: AgentProvider, fiveHour: Double?, sevenDay: Double?, others: Int = 0) {
            store.recordRateLimitTaskCost(RateLimitTaskCost(
                providerRaw: provider.rawValue, model: nil, projectId: nil, threadId: thread,
                threadTitle: "", startedAt: .now, endedAt: .now, fiveHourDelta: fiveHour,
                sevenDayDelta: sevenDay, concurrentRuns: others
            ))
        }
        record("original", .claudeCode, fiveHour: 1.5, sevenDay: 0.25)
        record("final", .claudeCode, fiveHour: nil, sevenDay: 0.5)
        record("final", .codex, fiveHour: 0, sevenDay: nil)
        record("final", .codex, fiveHour: 12, sevenDay: 4, others: 1)
        record("another-thread", .claudeCode, fiveHour: 50, sevenDay: 50)
        store.renameRateLimitTaskCosts(from: "original", to: "final")

        let totals = await reader.loadThreadRateLimitUsage(threadId: "final")
        XCTAssertEqual(totals.map(\.provider), [.claudeCode, .codex])
        let claude = try XCTUnwrap(totals.first)
        XCTAssertEqual(claude.fiveHour.percent, 1.5)
        XCTAssertTrue(claude.fiveHour.isPartial)
        XCTAssertEqual(claude.sevenDay.percent, 0.75)
        XCTAssertFalse(claude.sevenDay.isPartial)
        let codex = try XCTUnwrap(totals.last)
        XCTAssertEqual(codex.fiveHour.percent, 0)
        XCTAssertTrue(codex.fiveHour.isPartial)
        XCTAssertNil(codex.sevenDay.percent)
        let oldTotals = await reader.loadThreadRateLimitUsage(threadId: "original")
        XCTAssertTrue(oldTotals.isEmpty)
    }

    func testStartupSnapshotMatchesTheMainActorStore() async {
        let store = makeStore()
        let projectId = UUID()
        store.upsert(summary("session-a", projectId: projectId, title: "First"))
        store.upsert(summary("session-b", projectId: projectId, title: "Second"))
        store.setReviewPassed(sessionId: "session-a", passed: true)
        store.appendFileEdit(
            sessionId: "session-b",
            path: "/tmp/one.swift",
            hunks: [PreviewFile.EditHunk(oldString: "before", newString: "after")],
            containsWrite: true
        )
        store.upsertTodoSnapshot(sessionId: "session-a", items: [
            TodoItem(id: 1, content: "done", activeForm: "done", status: .completed),
            TodoItem(id: 2, content: "next", activeForm: "next", status: .inProgress)
        ])
        store.appendQueued(sessionKey: "session-b", message: QueuedMessage(text: "queued", attachments: []))

        let reader = ThreadStoreReader(container: store.container)
        let snapshot = await reader.loadStartupSnapshot()

        XCTAssertEqual(snapshot.summaries.map(\.id), store.loadAllSummaries().map(\.id))
        XCTAssertEqual(snapshot.reviewVerdicts, store.loadReviewVerdicts())
        XCTAssertEqual(snapshot.fileEditPresence, ThreadStore.fileEditPresence(in: store.context))
        XCTAssertEqual(snapshot.todoProgress, store.loadTodoProgressBySession())
        XCTAssertEqual(
            snapshot.queues.mapValues { $0.map(\.text) },
            ["session-b": store.loadQueue(sessionKey: "session-b").map(\.text)]
        )
    }

    func testDiffPreviewLoadsOnlyTheRequestedThreadsProjectFiles() async {
        let store = makeStore()
        let hunks = [PreviewFile.EditHunk(oldString: "before\n", newString: "after\n", newLineOffset: 4)]
        store.appendFileEdit(sessionId: "session-a", path: "/tmp/file.swift", hunks: hunks, containsWrite: false)
        store.appendFileEdit(sessionId: "session-a", path: "/tmp/.claude/plans/plan.md", hunks: hunks, containsWrite: true)
        store.appendFileEdit(sessionId: "session-b", path: "/tmp/other.swift", hunks: hunks, containsWrite: false)

        let reader = ThreadStoreReader(container: store.container)
        let edits = await reader.loadThreadDiffPreview(sessionId: "session-a")
        let count = await reader.loadVisibleFileEditCount(sessionId: "session-a")

        XCTAssertEqual(edits.map(\.path), ["/tmp/file.swift"])
        XCTAssertEqual(edits.first?.hunks, hunks)
        XCTAssertEqual(count, edits.count)
    }

    func testDiffPreviewAndBadgeExcludeIgnoredHistoryWithoutDeletingIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let repo = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("build"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await GitHelper.readOutput(["init", "-q"], at: repo.path)
        try "build/\n*.generated\n".write(to: repo.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        let tracked = repo.appendingPathComponent("tracked.generated")
        try "tracked".write(to: tracked, atomically: true, encoding: .utf8)
        _ = try await GitHelper.readOutput(["add", "-f", "--", tracked.lastPathComponent], at: repo.path)

        let store = makeStore()
        let outside = root.appendingPathComponent("outside.generated")
        for file in [repo.appendingPathComponent("build/old.swift"), tracked, outside] {
            store.appendFileEdit(
                sessionId: "session", path: file.path,
                hunks: [PreviewFile.EditHunk(oldString: "", newString: "created")], containsWrite: true
            )
        }
        let reader = ThreadStoreReader(container: store.container)
        let edits = await reader.loadThreadDiffPreview(sessionId: "session", directory: repo.path)
        let count = await reader.loadVisibleFileEditCount(sessionId: "session", directory: repo.path)
        XCTAssertEqual(edits.map(\.path), [tracked.path, outside.path])
        XCTAssertEqual(count, edits.count)
        XCTAssertEqual(store.fileEditCount(sessionId: "session"), 3)

        let nonGit = await reader.loadThreadDiffPreview(sessionId: "session", directory: root.path)
        XCTAssertEqual(nonGit.count, 3)
    }

    func testLargeDiffPreviewRetainsFirstEditOrderAcrossBatches() async throws {
        let store = makeStore()
        let paths = (0..<502).map { "/project/File-\($0).swift" }
        for (index, path) in paths.enumerated().reversed() {
            store.context.insert(ThreadFileEdit(
                sessionId: "session", path: path, name: "File-\(index).swift",
                hunks: [], containsWrite: true, firstEditedAt: Date(timeIntervalSince1970: Double(index))
            ))
        }
        try store.context.save()
        let reader = ThreadStoreReader(container: store.container)
        let edits = await reader.loadThreadDiffPreview(sessionId: "session")
        XCTAssertEqual(edits.map(\.path), paths)
    }

    private var baselineChanges: [DetectedShellFileChange] {
        (0..<300).map { index in
            DetectedShellFileChange(
                path: index == 0 ? "/repo/.env" : "/repo/vendor/file-\(index).swift",
                kind: .created, addedLines: 1, removedLines: 0, diff: "+fixture"
            )
        }
    }

    func testReadOnlyBaselineIsHiddenOnReloadWithoutDiscardingRealEdits() async throws {
        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let store = makeStore()
        app.threadStore = store
        let reader = ThreadStoreReader(container: store.container)
        let session = "reloaded"
        var call = ToolCall(
            id: "probe", name: "Bash",
            input: ["command": "/bin/zsh -lc 'rg needle | tail -12; git status --short; xcodebuild -version; ls | head'"],
            result: ""
        )
        let changes = baselineChanges
        call.setDetectedShellFileChanges(changes)
        let message = ChatMessage(role: .assistant, blocks: [.toolCall(call)])
        let hunks = [PreviewFile.EditHunk(oldString: "", newString: "fixture")]
        for path in [changes[0].path, changes[1].path, changes[2].path, "/repo/real.swift"] {
            store.appendFileEdit(sessionId: session, path: path, hunks: hunks, containsWrite: true)
        }
        store.appendFileEdit(sessionId: session, path: changes[2].path,
                             hunks: [.init(oldString: "fixture", newString: "updated")],
                             containsWrite: false, modifiedContent: "updated")
        for _ in 0..<2 {
            store.appendFileEdit(sessionId: session, path: changes[3].path, hunks: hunks,
                                 containsWrite: true, modifiedContent: "fixture\n")
        }
        store.upsertDetectedToolChanges(sessionId: session, toolCallId: call.id, changes: changes)
        let cleaned = app.rehydrateDetectedToolChanges(in: [message], sessionId: session)
        let cleanedCall = try XCTUnwrap(cleaned.first?.toolCalls.first)
        XCTAssertNil(cleanedCall.input[ToolCall.detectedFileChangesInputKey])
        XCTAssertEqual(cleanedCall.shellCommandInvocation, call.shellCommandInvocation)
        let visible = await store.resolveLegacyEditPaths(sessionId: session)
        XCTAssertEqual(visible, [changes[2].path, "/repo/real.swift"])
        XCTAssertEqual(store.visibleFileEditCount(sessionId: session), 2)

        // A subsequent real modification to a formerly misattributed path is visible.
        store.appendFileEdit(sessionId: session, path: changes[1].path, hunks: hunks, containsWrite: false)
        let filter = try XCTUnwrap(store.legacyShellEditFilters[session])
        let preview = await reader.loadThreadDiffPreview(sessionId: session, excluding: filter)
        let count = await reader.loadVisibleFileEditCount(sessionId: session, excluding: filter)
        let mobile = await reader.loadMobileSessionData(excluding: store.legacyShellEditFilters)
        let expected = Set([changes[1].path, changes[2].path, "/repo/real.swift"])
        XCTAssertEqual(Set(preview.map(\.path)), expected)
        XCTAssertEqual(Set(store.visibleFileEdits(sessionId: session).map(\.path)), expected)
        XCTAssertEqual(count, expected.count)
        XCTAssertEqual(mobile.fileEditCounts[session], expected.count)
        XCTAssertEqual(store.visibleFileEditCount(sessionId: session), expected.count)
        XCTAssertEqual(store.fileEditCount(sessionId: session), 5)
        XCTAssertEqual(store.loadDetectedToolChanges(sessionId: session)[call.id], changes)
        XCTAssertEqual(message.toolCalls.first?.detectedShellFileChanges, changes)

        // A corrected sidecar must win even if the original inline annotation is cached.
        let replacement = [DetectedShellFileChange(
            path: "/repo/real.swift", kind: .modified, addedLines: 1, removedLines: 1, diff: "+real"
        )]
        store.upsertDetectedToolChanges(sessionId: session, toolCallId: call.id, changes: replacement)
        let corrected = app.rehydrateDetectedToolChanges(in: [message], sessionId: session)
        XCTAssertEqual(corrected.first?.toolCalls.first?.detectedShellFileChanges, replacement)
        XCTAssertNil(store.legacyShellEditFilters[session])
    }

    func testLegacyFilterRequiresReadOnlyCommandAndLargeCreationOnlyBatch() {
        let store = makeStore()
        let changes = baselineChanges
        let modified = DetectedShellFileChange(path: "/repo/main.swift", kind: .modified, addedLines: 1, removedLines: 1, diff: "")
        let batches: [(String, [DetectedShellFileChange])] = [
            ("ls", changes), ("python3 generate.py", changes), ("ls", changes + [modified]),
            ("ls", Array(changes.prefix(1))), ("", changes)
        ]
        for (index, batch) in batches.enumerated() {
            let call = ToolCall(id: "tool", name: "Bash", input: ["command": .string(batch.0)], result: "")
            let message = ChatMessage(role: .assistant, blocks: [.toolCall(call)])
            let id = "session-\(index)"
            store.upsertDetectedToolChanges(sessionId: id, toolCallId: call.id, changes: batch.1)
            let restored = store.loadDetectedToolChanges(sessionId: id, messages: [message])
            XCTAssertEqual(restored[call.id], index == 0 ? [] : batch.1)
            XCTAssertEqual(store.legacyShellEditFilters[id] != nil, index == 0)
        }

        var failed = ToolCall(id: "failed", name: "Bash", input: ["command": "rg missing"], result: "", isError: true)
        failed.setDetectedShellFileChanges(changes)
        let message = ChatMessage(role: .assistant, blocks: [.toolCall(failed)])
        let restored = store.loadDetectedToolChanges(sessionId: "no-sidecar", messages: [message])
        XCTAssertEqual(restored[failed.id], [])
        XCTAssertNil(store.legacyShellEditFilters["no-sidecar"])
    }

    func testLegacyDiffRestoresHunkPositionsFromCompletedToolOutput() {
        let patch = ToolCall.FileChangeDiff(path: "/tmp/file.swift", diff: """
        @@ -2,2 +2,2 @@
         context
        -before
        +after
        @@ -9 +9 @@
        -previous
        +next
        """)
        let legacyEdit = FileEditSummary(path: patch.path, name: "file.swift", hunks: [patch.hunk], containsWrite: false)
        var message = ChatMessage(role: .assistant, content: "")
        message.appendToolCall(ToolCall(id: "failed", name: "Edit", input: [
            "changes": [["path": .string(patch.path), "diff": .string(patch.diff)]],
        ], result: "Failed", isError: true))
        let unchanged = AppState.restoreLegacyPatchHunks(in: [legacyEdit], from: [message])
        XCTAssertEqual(unchanged.first?.hunks, [patch.hunk])

        message.appendToolCall(ToolCall(id: "completed", name: "Edit", input: [
            "changes": [["path": .string(patch.path), "diff": .string(patch.diff)]],
        ], result: "Applied"))
        let restored = AppState.restoreLegacyPatchHunks(in: [legacyEdit], from: [message])
        XCTAssertEqual(restored.first?.hunks.map(\.newLineOffset), [1, 8])
        XCTAssertEqual(restored.first?.hunks.first?.newString, "context\nafter\n")
    }

    func testCheckoutBranchSurvivesSessionRenameWithoutAnAISummary() async {
        let store = makeStore()
        let projectId = UUID()
        store.upsert(summary("pending", projectId: projectId, title: "New thread"))
        store.upsert(summary("real", projectId: projectId, title: "New thread"))
        store.setCheckoutBranch(sessionId: "pending", branch: "feature")
        store.renameId(from: "pending", to: "real")
        store.upsert(summary("real", projectId: projectId, title: "Updated title"))
        store.upsertThreadSummaryTitle(sessionId: "older", projectId: projectId, branch: "legacy", title: "Older")
        store.upsertThreadSummaryTitle(sessionId: "no-branch", projectId: projectId, branch: "unknown", title: "No branch")

        let reader = ThreadStoreReader(container: store.container)
        let branches = await reader.loadThreadBranches()

        XCTAssertEqual(branches, ["real": ["feature"], "older": ["legacy"]])
        let startup = await reader.loadStartupSnapshot()
        XCTAssertEqual(startup.branches, branches)
        XCTAssertNil(store.threadSummaryItem(sessionId: "real"))
    }

    func testPullRequestMatchingUsesCommittedEditsAndRequiresOneMatchingPR() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.path
        let file = directory.appending(path: "Feature File.swift")
        let before = "let value = 1\n"
        let after = "let value = 2\n"

        func git(_ arguments: [String]) async throws -> String {
            let output = await GitHelper.run(arguments, at: path)
            return try XCTUnwrap(output).trimmingCharacters(in: .newlines)
        }

        _ = try await git(["init", "-b", "main"])
        try before.write(to: file, atomically: true, encoding: .utf8)
        _ = try await git(["add", "--", file.lastPathComponent])
        let author = ["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false"]
        _ = try await git(author + ["commit", "-m", "Base"])
        let base = try await git(["rev-parse", "HEAD"])

        let store = makeStore()
        let project = Project(name: "Repo", path: path, gitHubRepo: "owner/repo")
        let threads = ["before-branch", "same-file-other-edit", "ambiguous-edit"].map {
            summary($0, projectId: project.id, title: $0)
        }
        for thread in threads {
            store.upsert(thread)
            let edited = thread.id == "same-file-other-edit" ? "let value = 3\n" : after
            store.appendFileEdit(
                sessionId: thread.id, path: file.path,
                hunks: [PreviewFile.EditHunk(oldString: before, newString: edited)],
                containsWrite: false, originalContent: before, modifiedContent: edited,
                isAmbiguous: thread.id == "ambiguous-edit"
            )
        }

        try after.write(to: file, atomically: true, encoding: .utf8)
        _ = try await git(["checkout", "-b", "feature"])
        _ = try await git(author + ["commit", "-am", "Commit the saved edit"])
        let head = try await git(["rev-parse", "HEAD"])

        func revision(_ number: Int) -> ThreadPullRequestRevision {
            ThreadPullRequestRevision(
                repositoryFullName: "Owner/Repo", number: number, state: "merged", htmlUrl: nil,
                baseSha: base, headSha: head, updatedAt: FlexibleTimestamp(date: .now)
            )
        }
        let reader = ThreadStoreReader(container: store.container)
        let matcher = ThreadPullRequestMatcher()
        let matches = await matcher.match([revision(375)], to: threads, in: [project], reader: reader)
        XCTAssertEqual(Set(matches.keys), ["before-branch"])
        XCTAssertEqual(matches["before-branch"]?.url.absoluteString, "https://github.com/owner/repo/pull/375")
        XCTAssertEqual(matches["before-branch"]?.state, .merged)

        let ambiguous = await matcher.match([revision(375), revision(376)], to: threads, in: [project], reader: reader)
        XCTAssertTrue(ambiguous.isEmpty)
    }

    /// The sidebar list is the one index the launch path publishes before the
    /// maintenance sweeps run, and reloads afterwards — so ordering (most
    /// recently updated first) has to survive the move to the reader.
    func testSummariesComeBackNewestFirst() async {
        let store = makeStore()
        let projectId = UUID()
        var older = summary("older", projectId: projectId, title: "Older")
        older.updatedAt = Date(timeIntervalSince1970: 1_000)
        var newer = summary("newer", projectId: projectId, title: "Newer")
        newer.updatedAt = Date(timeIntervalSince1970: 9_000)
        store.upsert(older)
        store.upsert(newer)

        let reader = ThreadStoreReader(container: store.container)

        let ids = await reader.loadSummaries().map(\.id)

        XCTAssertEqual(ids, ["newer", "older"])
    }

    func testStartupSnapshotIsEmptyForAFreshStore() async {
        let reader = ThreadStoreReader(container: makeStore().container)
        let snapshot = await reader.loadStartupSnapshot()

        XCTAssertTrue(snapshot.summaries.isEmpty)
        XCTAssertTrue(snapshot.reviewVerdicts.isEmpty)
        XCTAssertTrue(snapshot.fileEditPresence.isEmpty)
        XCTAssertTrue(snapshot.todoProgress.isEmpty)
        XCTAssertTrue(snapshot.queues.isEmpty)
    }
}
