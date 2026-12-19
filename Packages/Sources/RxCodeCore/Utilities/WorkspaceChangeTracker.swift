import Foundation
import os

#if os(macOS)
import CoreServices

// MARK: - Detected Workspace Edit

/// Full per-file mutation payload emitted by `WorkspaceChangeTracker` when a
/// shell/script tool call completes.
public struct WorkspaceDetectedEdit: Sendable, Equatable {
    /// Preferred project-aligned absolute path on disk.
    public let path: String
    public let kind: DetectedFileChangeKind
    /// Exact content prior to this command (`nil` when newly created).
    public let beforeContent: String?
    /// Exact content after this command (`nil` when deleted).
    public let afterContent: String?
    /// Anchored hunks for `ThreadFileEdit` persistence and interleaved rendering.
    public let hunks: [PreviewFile.EditHunk]
    /// Compact metadata + unified diff attached directly to `ToolCall.input` for chat UI.
    public let chatChange: DetectedShellFileChange

    public init(
        path: String,
        kind: DetectedFileChangeKind,
        beforeContent: String?,
        afterContent: String?,
        hunks: [PreviewFile.EditHunk],
        chatChange: DetectedShellFileChange
    ) {
        self.path = path
        self.kind = kind
        self.beforeContent = beforeContent
        self.afterContent = afterContent
        self.hunks = hunks
        self.chatChange = chatChange
    }
}

// MARK: - Registry

/// Shared process-wide registry maintaining one `WorkspaceChangeTracker` actor
/// per canonical workspace root directory.
public actor WorkspaceChangeTrackerRegistry {
    public static let shared = WorkspaceChangeTrackerRegistry()

    private var trackersByCanonicalRoot: [String: WorkspaceChangeTracker] = [:]

    public init() {}

    public func tracker(for rootPath: String) -> WorkspaceChangeTracker? {
        let trimmed = rootPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let canonical = URL(fileURLWithPath: trimmed).resolvingSymlinksInPath().standardizedFileURL.path
        if let existing = trackersByCanonicalRoot[canonical] {
            return existing
        }
        let created = WorkspaceChangeTracker(preferredRootPath: trimmed, canonicalRootPath: canonical)
        trackersByCanonicalRoot[canonical] = created
        return created
    }
}

// MARK: - Per-Workspace Non-Blocking Change Tracker

/// Tracks per-thread file changes caused by shell commands and scripts inside a
/// workspace root without blocking or serializing concurrent agent executions.
///
/// Combines:
/// 1. A rolling content ledger (`lastKnownContent` per canonical file path),
/// 2. Continuous `FSEventStream` (`FileEvents | NoDefer`) + synchronous flush,
/// 3. Git porcelain (`git status --porcelain=v1 -z --untracked-files=all`) or
///    bounded non-git directory mtime sweeps so zero-latency scripts never drop events,
/// 4. Live `ProcessTreeProbe` open-FD sampling when multiple shell spans overlap,
/// 5. `WorkspaceChangeAttribution` multi-signal attribution.
public actor WorkspaceChangeTracker {

    // MARK: - Types

    struct LedgerEntry {
        var content: String?
        var mtime: TimeInterval?
        var fileSize: Int?
    }

    enum DiskFileState {
        case text(content: String, mtime: TimeInterval?, size: Int)
        case absent
        case ignored
    }

    struct StreamRegistration {
        var sessionKey: String
        var cwd: String
        var rootPid: Int32?
    }

    final class FSEventBridge: @unchecked Sendable {
        weak var tracker: WorkspaceChangeTracker?
        private let lock = NSLock()
        private var paths: [String] = []

        init(tracker: WorkspaceChangeTracker) {
            self.tracker = tracker
        }

        func append(_ newPaths: [String]) {
            lock.withLock { paths.append(contentsOf: newPaths) }
        }

        func takePaths() -> [String] {
            lock.withLock {
                defer { paths.removeAll(keepingCapacity: true) }
                return paths
            }
        }
    }

    // MARK: - Constants

    static let maxTrackedFileBytes = 1_500_000
    static let maxNonGitSeedFiles = 4_000
    static let ignoredDirectoryNames: Set<String> = [
        ".git", ".hg", ".svn", ".build", ".swiftpm", ".toolchains", "SourcePackages",
        "node_modules", "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache",
        ".next", ".nuxt", ".turbo", ".parcel-cache", ".venv", "venv",
        "Pods", "Carthage", ".gradle",
    ]
    static func isIgnoredDirectory(_ name: String) -> Bool {
        ignoredDirectoryNames.contains(name) || name.hasSuffix("DerivedData")
    }
    static let ignoredExtensions: Set<String> = [
        "o", "a", "dylib", "so", "dll", "exe", "pyc", "pyo", "class",
        "d", "dia", "swiftmodule", "swiftdoc", "swiftsourceinfo",
        "swp", "swo", "tmp", "bak", "DS_Store",
        "png", "jpg", "jpeg", "gif", "webp", "ico", "icns", "pdf",
        "mp3", "mp4", "mov", "wav", "zip", "tar", "gz", "xz", "7z",
        "sqlite", "sqlite-wal", "sqlite-shm", "db", "store", "store-wal", "store-shm",
    ]

    // MARK: - State

    public let preferredRootPath: String
    public let canonicalRootPath: String

    let logger = Logger(subsystem: "com.claudework", category: "WorkspaceChangeTracker")
    let fsQueue = DispatchQueue(label: "com.claudework.WorkspaceChangeTracker.fsevents", qos: .userInitiated)

    private var baselineTask: Task<Void, Error>?
    private var truncatedSeedDate: Date?
    private var collectingChanges = false
    private var collectionWaiters: [CheckedContinuation<Void, Never>] = []
    var gitRepoRoot: String?
    var ledger: [String: LedgerEntry] = [:]

    var activeStreams: [UUID: StreamRegistration] = [:]
    /// Keyed by `spanKey(streamId:toolUseId:)`.
    var activeSpans: [String: ActiveShellSpan] = [:]
    /// Guards against delayed `upsertShellSpan` tasks re-opening spans already ended by `endShellSpan`.
    var completedSpanKeys: Set<String> = []
    /// Paths delivered by `FSEvents` since the last full ledger sync.
    var pendingEventPaths = Set<String>()
    /// Records which `spanId`s were active when an FSEvent arrived for `canonicalPath`.
    var observedSpanIdsByPath: [String: Set<UUID>] = [:]
    /// Records `streamId`s observed holding a writable FD on `canonicalPath`.
    var writerStreamsByPath: [String: Set<UUID>] = [:]
    var probeSamplerTask: Task<Void, Never>?

    var fsEventStream: FSEventStreamRef?
    var fsEventBridgePtr: UnsafeMutableRawPointer?
    var fsEventFlushCount = 0

    // MARK: - Init

    public init(preferredRootPath: String, canonicalRootPath: String) {
        self.preferredRootPath = (preferredRootPath as NSString).standardizingPath
        self.canonicalRootPath = canonicalRootPath
    }

    // MARK: - Stream Lifecycle

    /// Registers an active agent turn stream. When transitioning from 0 → 1
    /// active streams, refreshes the baseline ledger so pre-turn external edits
    /// are never attributed to the upcoming turn.
    public func streamDidStart(
        streamId: UUID,
        sessionKey: String,
        cwd: String,
        rootPid: Int32? = nil
    ) async {
        let resolvedCwd = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().standardizedFileURL.path
        activeStreams[streamId] = StreamRegistration(sessionKey: sessionKey, cwd: resolvedCwd, rootPid: rootPid)
        _ = await ensureWorkspaceBaseline()
    }

    public func updateStreamRootPid(streamId: UUID, rootPid: Int32?) {
        guard rootPid != nil else { return }
        activeStreams[streamId]?.rootPid = rootPid
        for (key, var span) in activeSpans where span.streamId == streamId {
            span.rootPid = rootPid
            activeSpans[key] = span
        }
        updateProbeSamplerIfNeeded()
    }

    public func renameSession(from oldKey: String, to newKey: String) {
        guard !oldKey.isEmpty, !newKey.isEmpty, oldKey != newKey else { return }
        for (id, var reg) in activeStreams where reg.sessionKey == oldKey {
            reg.sessionKey = newKey
            activeStreams[id] = reg
        }
        for (key, var span) in activeSpans where span.sessionKey == oldKey {
            span.sessionKey = newKey
            activeSpans[key] = span
        }
    }

    public func streamDidEnd(streamId: UUID) {
        activeStreams.removeValue(forKey: streamId)
        for (key, span) in Array(activeSpans) where span.streamId == streamId {
            activeSpans.removeValue(forKey: key)
        }
        let streamPrefix = "\(streamId.uuidString)|"
        completedSpanKeys = completedSpanKeys.filter { !$0.hasPrefix(streamPrefix) }
        updateProbeSamplerIfNeeded()
        if activeStreams.isEmpty, activeSpans.isEmpty {
            baselineTask?.cancel()
            baselineTask = nil
            stopFSEventsIfIdle()
        }
    }

    // MARK: - Structured Edit Sync

    /// Updates the rolling ledger when a structured `Edit`/`MultiEdit`/`Write`
    /// tool call modifies `path` so a subsequent `Bash` command in the same turn
    /// only sees deltas beyond the structured edit.
    public func recordStructuredEdit(path: String, modifiedContent: String?) async {
        guard await ensureWorkspaceBaseline() else { return }
        let canonical = toCanonicalPath(path)
        guard isInsideWorkspace(canonical) else { return }
        if let modifiedContent {
            let attrs = try? FileManager.default.attributesOfItem(atPath: canonical)
            let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970
            let size = attrs?[.size] as? Int
            ledger[canonical] = LedgerEntry(content: modifiedContent, mtime: mtime, fileSize: size)
        } else {
            refreshLedgerEntryFromDisk(canonicalPath: canonical)
        }
        pendingEventPaths.remove(canonical)
    }

    // MARK: - Shell Span Lifecycle

    /// Opens or enriches an active shell execution span (`toolCallStarted` /
    /// `toolCallInput` / `assistant(toolUse)`). Never blocks command execution.
    public func upsertShellSpan(
        streamId: UUID,
        sessionKey: String,
        toolUseId: String,
        command: String?,
        cwd: String? = nil,
        rootPid: Int32? = nil,
        extraScriptPath: String? = nil
    ) async {
        guard await ensureWorkspaceBaseline() else { return }
        startFSEventsIfNeeded()

        let key = spanKey(streamId: streamId, toolUseId: toolUseId)
        guard !completedSpanKeys.contains(key) else { return }

        if activeSpans.isEmpty {
            // Another update may supply the command while we drain pre-span events.
            // Read the current span only after this suspension.
            let baseline = baselineTask
            await flushFSEvents()
            guard baselineTask == baseline, !completedSpanKeys.contains(key) else { return }
        }
        let existing = activeSpans[key]
        let cmdString = command ?? ""
        if cmdString.isEmpty, let existing, !existing.command.isEmpty { return }
        let resolvedCwd = cwd.map {
            URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path
        } ?? existing?.cwd ?? activeStreams[streamId]?.cwd ?? canonicalRootPath
        let extraScripts = loadReferencedScripts(for: cmdString, cwd: resolvedCwd, extraScriptPath: extraScriptPath)
        let tokens = ShellCommandClassifier.extractCandidatePathTokens(
            from: cmdString, extraScriptContents: extraScripts
        )
        activeSpans[key] = ActiveShellSpan(
            spanId: existing?.spanId ?? UUID(),
            sessionKey: activeStreams[streamId]?.sessionKey ?? sessionKey,
            streamId: streamId,
            toolUseId: toolUseId,
            command: cmdString,
            cwd: resolvedCwd,
            disposition: cmdString.isEmpty ? .mutatingOrUnknown : ShellCommandClassifier.classify(cmdString),
            rootPid: rootPid ?? activeStreams[streamId]?.rootPid ?? existing?.rootPid,
            startedAt: existing?.startedAt ?? Date(),
            candidateTokens: tokens.union(existing?.candidateTokens ?? [])
        )

        updateProbeSamplerIfNeeded()
    }

    // Git calls suspend this actor. Keep other completing spans available for
    // attribution until the previous scan has advanced the workspace ledger.
    private func beginCollection() async {
        if collectingChanges {
            await withCheckedContinuation { collectionWaiters.append($0) }
        } else {
            collectingChanges = true
        }
    }

    private func endCollection() {
        if collectionWaiters.isEmpty {
            collectingChanges = false
        } else {
            collectionWaiters.removeFirst().resume()
        }
    }

    /// Completes a shell execution span on `tool_result`, diffs candidate
    /// workspace files against the rolling ledger, resolves concurrent multi-thread
    /// ownership, advances the ledger for owned deltas, and returns the exact
    /// per-file edits attributed to this tool call.
    public func endShellSpan(
        streamId: UUID,
        sessionKey: String,
        toolUseId: String,
        fallbackCommand: String? = nil,
        cwd: String? = nil,
        rootPid: Int32? = nil,
        extraScriptPath: String? = nil
    ) async -> [WorkspaceDetectedEdit] {
        guard await ensureWorkspaceBaseline() else { return [] }
        await beginCollection()
        defer { endCollection() }
        guard !completedSpanKeys.contains(spanKey(streamId: streamId, toolUseId: toolUseId)) else { return [] }

        let completingSpan = finishShellSpan(
            streamId: streamId, sessionKey: sessionKey, toolUseId: toolUseId,
            fallbackCommand: fallbackCommand, cwd: cwd, rootPid: rootPid, extraScriptPath: extraScriptPath
        )
        updateProbeSamplerIfNeeded()

        // Fast-path skip: if this command is strictly readOnly (`ls`, `rg`, `git status`),
        // no FSEvents arrived, and we aren't holding any write FDs, avoid spawning `git status`
        // on every single `rg` / `ls` call!
        await flushFSEvents()
        if completingSpan.disposition == .readOnly,
           pendingEventPaths.isEmpty,
           writerStreamsByPath.values.allSatisfy({ !$0.contains(streamId) }) {
            return []
        }

        let edits = await collectChanges(completing: [completingSpan], explicitOwners: [:])
        return edits[toolUseId] ?? []
    }

    private func finishShellSpan(
        streamId: UUID, sessionKey: String, toolUseId: String, fallbackCommand: String?,
        cwd: String?, rootPid: Int32?, extraScriptPath: String?
    ) -> ActiveShellSpan {
        let key = spanKey(streamId: streamId, toolUseId: toolUseId)
        completedSpanKeys.insert(key)
        let existing = activeSpans.removeValue(forKey: key)
        // The completed tool can carry more recent input than its asynchronous span updates.
        if var span = existing, (fallbackCommand ?? "").isEmpty || span.command == fallbackCommand {
            span.endedAt = Date()
            return span
        }

        // Input or span registration can still be in flight when the result arrives.
        let resolvedCwd = cwd.map {
            URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path
        } ?? existing?.cwd ?? activeStreams[streamId]?.cwd ?? canonicalRootPath
        let command = fallbackCommand ?? ""
        let scripts = loadReferencedScripts(for: command, cwd: resolvedCwd, extraScriptPath: extraScriptPath)
        return ActiveShellSpan(
            spanId: existing?.spanId ?? UUID(), sessionKey: sessionKey, streamId: streamId,
            toolUseId: toolUseId, command: command, cwd: resolvedCwd,
            disposition: command.isEmpty ? .mutatingOrUnknown : ShellCommandClassifier.classify(command),
            rootPid: rootPid ?? activeStreams[streamId]?.rootPid ?? existing?.rootPid,
            startedAt: existing?.startedAt ?? Date(), endedAt: Date(),
            candidateTokens: ShellCommandClassifier.extractCandidatePathTokens(
                from: command, extraScriptContents: scripts
            )
        )
    }

    /// Some clients end a turn without sending a result for every started item.
    /// Check the outstanding tools together so each disk delta has one owner,
    /// even when several commands overlapped a structured patch.
    public func reconcileUnfinishedTools(
        _ calls: [ToolCall], streamId: UUID, sessionKey: String
    ) async -> [String: [WorkspaceDetectedEdit]] {
        guard await ensureWorkspaceBaseline() else { return [:] }
        await beginCollection()
        defer { endCollection() }
        var owners: [String: (id: String, patch: ToolCall.FileChangeDiff)] = [:]
        var spans: [ActiveShellSpan] = []
        for call in calls where call.result == nil && !call.isError {
            for patch in call.fileChangeDiffs {
                owners[toCanonicalPath(patch.path)] = (call.id, patch)
            }
            guard call.isShellExecutionTool,
                  !completedSpanKeys.contains(spanKey(streamId: streamId, toolUseId: call.id)) else { continue }
            let span = finishShellSpan(
                streamId: streamId, sessionKey: sessionKey, toolUseId: call.id,
                fallbackCommand: call.shellCommandString, cwd: call.shellWorkingDirectory,
                rootPid: nil, extraScriptPath: call.referencedScriptPath
            )
            if !span.command.isEmpty, span.disposition != .readOnly { spans.append(span) }
        }
        updateProbeSamplerIfNeeded()
        guard !spans.isEmpty || !owners.isEmpty else { return [:] }
        await flushFSEvents()
        return await collectChanges(completing: spans, explicitOwners: owners)
    }

    private func collectChanges(
        completing spans: [ActiveShellSpan], explicitOwners: [String: (id: String, patch: ToolCall.FileChangeDiff)]
    ) async -> [String: [WorkspaceDetectedEdit]] {
        var candidates = Set(explicitOwners.keys)
        if !spans.isEmpty {
            candidates.formUnion(await discoverModifiedPathsFromWorkspace())
        }
        let completingIDs = Set(spans.map(\.spanId))
        let allCandidateSpans = spans + Array(activeSpans.values)
        var detectedEdits: [String: [WorkspaceDetectedEdit]] = [:]

        for canonicalPath in candidates.sorted() {
            guard shouldTrackPathStructure(canonicalPath) else {
                pendingEventPaths.remove(canonicalPath)
                observedSpanIdsByPath.removeValue(forKey: canonicalPath)
                writerStreamsByPath.removeValue(forKey: canonicalPath)
                continue
            }

            let diskState = readDiskFileState(at: canonicalPath)
            if case .ignored = diskState {
                pendingEventPaths.remove(canonicalPath)
                continue
            }

            let afterContent: String?
            let afterMtime: TimeInterval?
            let afterSize: Int?
            switch diskState {
            case .text(let text, let mtime, let size):
                afterContent = text
                afterMtime = mtime
                afterSize = size
            case .absent:
                afterContent = nil
                afterMtime = nil
                afterSize = nil
            case .ignored:
                continue
            }

            let beforeContent = await resolveBaselineContent(for: canonicalPath)
            guard let extracted = SnapshotDiffExtractor.extract(before: beforeContent, after: afterContent) else {
                // Content matches baseline (e.g. `touch` on existing file or reverted write).
                ledger[canonicalPath] = LedgerEntry(content: afterContent, mtime: afterMtime, fileSize: afterSize)
                pendingEventPaths.remove(canonicalPath)
                observedSpanIdsByPath.removeValue(forKey: canonicalPath)
                writerStreamsByPath.removeValue(forKey: canonicalPath)
                continue
            }

            let writers = writerStreamsByPath[canonicalPath] ?? []
            let observers = observedSpanIdsByPath[canonicalPath] ?? []
            let attribution = WorkspaceChangeAttribution.resolve(
                filePath: canonicalPath,
                rootPath: canonicalRootPath,
                candidates: allCandidateSpans,
                writerStreamIds: writers,
                observedBySpanIds: observers
            )
            // A proposed patch alone is not evidence of a write. An external editor
            // may have changed the same file while the approval was outstanding.
            let explicitOwner = explicitOwners[canonicalPath].flatMap { item in
                item.patch.matchesDiskChange(extracted.kind, after: afterContent) ? item.id : nil
            }
            guard let owner = explicitOwner ?? attribution?.winningSpan.toolUseId else {
                // External user/IDE edit while only read-only agent tools were active:
                // advance ledger silently so no future agent command claims it.
                ledger[canonicalPath] = LedgerEntry(content: afterContent, mtime: afterMtime, fileSize: afterSize)
                pendingEventPaths.remove(canonicalPath)
                observedSpanIdsByPath.removeValue(forKey: canonicalPath)
                writerStreamsByPath.removeValue(forKey: canonicalPath)
                continue
            }

            if explicitOwner != nil || attribution.map({ completingIDs.contains($0.winningSpan.spanId) }) == true {
                // Owned by this completing span: advance ledger and emit!
                ledger[canonicalPath] = LedgerEntry(content: afterContent, mtime: afterMtime, fileSize: afterSize)
                pendingEventPaths.remove(canonicalPath)
                observedSpanIdsByPath.removeValue(forKey: canonicalPath)
                writerStreamsByPath.removeValue(forKey: canonicalPath)

                let preferredPath = toPreferredPath(canonicalPath)
                let chatChange = DetectedShellFileChange(
                    path: preferredPath,
                    kind: extracted.kind,
                    addedLines: extracted.addedLines,
                    removedLines: extracted.removedLines,
                    diff: extracted.unifiedDiff,
                    isAmbiguous: explicitOwner == nil && attribution?.isAmbiguous == true
                )
                detectedEdits[owner, default: []].append(WorkspaceDetectedEdit(
                    path: preferredPath,
                    kind: extracted.kind,
                    beforeContent: beforeContent,
                    afterContent: afterContent,
                    hunks: extracted.editHunks,
                    chatChange: chatChange
                ))
            } else {
                // Owned by another STILL-ACTIVE span in another thread: leave
                // `ledger[canonicalPath]` at its pre-edit state and keep the path
                // queued in `pendingEventPaths` so the owning span collects its
                // full cumulative delta when it finishes.
                pendingEventPaths.insert(canonicalPath)
            }
        }

        return detectedEdits
    }

    // MARK: - Initialization & Baseline Seeding

    /// Stream registration and tool results can arrive concurrently. Share both
    /// Git discovery and ledger seeding so an early result can't scan a Git
    /// checkout as an uninitialized, non-Git directory.
    private func ensureWorkspaceBaseline() async -> Bool {
        let task = baselineTask ?? Task { try await syncIdleWorkspaceToLedger() }
        baselineTask = task
        do {
            try await task.value
            return baselineTask == task
        } catch {
            // Retry on the next tool, without invalidating a newer stream's scan.
            guard baselineTask == task else { return false }
            logger.error("Workspace baseline unavailable: \(error.localizedDescription)")
            baselineTask = nil
            return false
        }
    }

    /// Absorbs pre-existing dirty/untracked files before the first span runs.
    private func syncIdleWorkspaceToLedger() async throws {
        let root = try await GitHelper.workingTreeRoot(at: canonicalRootPath)
        let gitRoot = root.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path }
        let dirtyPaths: Set<String>?
        if let gitRoot {
            dirtyPaths = try await gitPorcelainPaths(at: gitRoot)
        } else {
            dirtyPaths = nil
        }
        await flushFSEvents()
        // The last stream may have ended while Git or FSEvents was running.
        try Task.checkCancellation()
        gitRepoRoot = gitRoot
        pendingEventPaths.removeAll()
        observedSpanIdsByPath.removeAll()
        writerStreamsByPath.removeAll()
        ledger.removeAll(keepingCapacity: true)
        if let dirtyPaths {
            truncatedSeedDate = nil
            for canonicalPath in dirtyPaths.map(toCanonicalPath) where shouldTrackPathStructure(canonicalPath) {
                refreshLedgerEntryFromDisk(canonicalPath: canonicalPath)
            }
        } else {
            let started = Date()
            let files = scanNonGitTextFiles()
            truncatedSeedDate = files.count == Self.maxNonGitSeedFiles ? started : nil
            for canonicalPath in files where shouldTrackPathStructure(canonicalPath) {
                refreshLedgerEntryFromDisk(canonicalPath: canonicalPath)
            }
        }
        startFSEventsIfNeeded()
    }

    func refreshLedgerEntryFromDisk(canonicalPath: String) {
        switch readDiskFileState(at: canonicalPath) {
        case .text(let content, let mtime, let size):
            ledger[canonicalPath] = LedgerEntry(content: content, mtime: mtime, fileSize: size)
        case .absent:
            ledger[canonicalPath] = LedgerEntry(content: nil, mtime: nil, fileSize: nil)
        case .ignored:
            ledger.removeValue(forKey: canonicalPath)
        }
    }

    /// Resolves the "before" content of `canonicalPath` prior to the current span:
    /// 1. `ledger[canonicalPath]` if already tracked in the rolling ledger,
    /// 2. Git index (`:0:<rel>`) or `HEAD:<rel>` if clean in Git prior to this span,
    /// 3. `nil` if newly created.
    private func resolveBaselineContent(for canonicalPath: String) async -> String? {
        if let entry = ledger[canonicalPath] {
            return entry.content
        }
        guard let gitRoot = gitRepoRoot else { return nil }
        let prefix = gitRoot.hasSuffix("/") ? gitRoot : gitRoot + "/"
        guard canonicalPath.hasPrefix(prefix) else { return nil }
        let repoRelPath = String(canonicalPath.dropFirst(prefix.count))
        if let indexContent = await GitHelper.run(["show", ":0:\(repoRelPath)"], at: gitRoot) {
            return indexContent
        }
        if let headContent = await GitHelper.run(["show", "HEAD:\(repoRelPath)"], at: gitRoot) {
            return headContent
        }
        return nil
    }

    // MARK: - Workspace Delta Discovery

    private func discoverModifiedPathsFromWorkspace() async -> Set<String> {
        var paths = pendingEventPaths
        if let gitRoot = gitRepoRoot {
            guard let statusPaths = try? await gitPorcelainPaths(at: gitRoot) else { return [] }
            paths.formUnion(statusPaths.lazy.map(toCanonicalPath).filter(isInsideWorkspace))
            // Also include any file in `ledger` that might have been restored back
            // to clean HEAD (so `git status` no longer lists it, even though it
            // changed relative to `ledger` during `git checkout -- file`!).
            for (path, entry) in ledger {
                let attrs = try? FileManager.default.attributesOfItem(atPath: path)
                let exists = attrs != nil
                if !exists, entry.content != nil {
                    paths.insert(path)
                } else if exists, entry.content == nil {
                    paths.insert(path)
                } else if let attrs {
                    let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970
                    let size = attrs[.size] as? Int
                    if mtime != entry.mtime || size != entry.fileSize {
                        paths.insert(path)
                    }
                }
            }

            // Git status already applies ignore rules and includes staged deletions.
            // Check other candidates against the current rules, including symlink
            // targets and paths that already have a content baseline in the ledger.
            let pathsToCheck = paths.subtracting(statusPaths)
            let ignored = await GitHelper.checkIgnoredPaths(pathsToCheck, at: gitRoot)
            // Only use Git status paths if the ignore check fails.
            let skippedPaths = ignored ?? pathsToCheck
            pendingEventPaths.subtract(skippedPaths)
            for path in skippedPaths {
                observedSpanIdsByPath.removeValue(forKey: path)
                writerStreamsByPath.removeValue(forKey: path)
            }
            for path in ignored ?? [] {
                ledger.removeValue(forKey: path)
            }
            return paths.subtracting(skippedPaths)
        } else {
            let currentFiles = Set(scanNonGitTextFiles())
            for path in currentFiles {
                let attrs = try? FileManager.default.attributesOfItem(atPath: path)
                guard let entry = ledger[path] else {
                    // A bounded enumeration may surface older files in a different
                    // order. Keep event candidates and require a recent write for
                    // unseen paths discovered only by this scan.
                    if let truncatedSeedDate,
                       (attrs?[.modificationDate] as? Date ?? .distantPast) < truncatedSeedDate {
                        continue
                    }
                    paths.insert(path)
                    continue
                }
                let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970
                let size = attrs?[.size] as? Int
                if mtime != entry.mtime || size != entry.fileSize {
                    paths.insert(path)
                }
            }
            for (path, entry) in ledger where entry.content != nil && !currentFiles.contains(path) {
                if !FileManager.default.fileExists(atPath: path) {
                    paths.insert(path)
                }
            }
            return paths
        }
    }

    private func gitPorcelainPaths(at gitRoot: String) async throws -> Set<String> {
        let raw = try await GitHelper.readOutput(
            ["--no-optional-locks", "status", "--porcelain=v1", "-z", "--untracked-files=all", "--", canonicalRootPath],
            at: gitRoot, timeout: 15
        )

        let tokens = raw.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var paths = Set<String>()
        func insertPath(_ relativePath: String, removedFromIndex: Bool) {
            let path = (gitRoot as NSString).appendingPathComponent(relativePath)
            // An index removal can leave an ignored file on disk. Git gives any
            // visible untracked replacement its own status entry.
            if removedFromIndex, FileManager.default.fileExists(atPath: path) { return }
            paths.insert(path)
        }

        var idx = 0
        while idx < tokens.count {
            let entry = tokens[idx]
            idx += 1
            guard entry.count >= 4 else { continue }
            let chars = Array(entry)
            let x = chars[0]
            let y = chars[1]
            let relPath = String(entry.dropFirst(3))
            insertPath(relPath, removedFromIndex: x == "D" && y == " ")
            // Rename or copy in porcelain `-z` has a second NUL token for the original path!
            if x == "R" || y == "R" || x == "C" || y == "C", idx < tokens.count {
                let origRel = tokens[idx]
                idx += 1
                if !origRel.isEmpty {
                    insertPath(origRel, removedFromIndex: x == "R")
                }
            }
        }
        return paths
    }

    private func scanNonGitTextFiles() -> [String] {
        let rootURL = URL(fileURLWithPath: canonicalRootPath, isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey],
            options: [.skipsPackageDescendants]
        ) else {
            return []
        }

        var results: [String] = []
        for case let fileURL as URL in enumerator {
            let name = fileURL.lastPathComponent
            if Self.isIgnoredDirectory(name) {
                enumerator.skipDescendants()
                continue
            }
            let values = try? fileURL.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if values?.isDirectory == true { continue }
            guard values?.isRegularFile == true else { continue }
            let canonical = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard shouldTrackPathStructure(canonical) else { continue }
            results.append(canonical)
            if results.count >= Self.maxNonGitSeedFiles { break }
        }
        return results
    }
}

private extension ToolCall.FileChangeDiff {
    func matchesDiskChange(_ actual: DetectedFileChangeKind, after: String?) -> Bool {
        // A later update in the same batch can target a newly created file.
        if kind == .created, actual != .created { return false }
        if kind == .deleted { return actual == .deleted }
        guard let after else { return kind == nil && actual == .deleted }
        if diff == after { return true }
        return anchoredHunks.allSatisfy { hunk in
            let new = hunk.newString.trimmingCharacters(in: .newlines)
            if !new.isEmpty { return after.contains(new) }
            let old = hunk.oldString.trimmingCharacters(in: .newlines)
            return old.isEmpty ? after.isEmpty : !after.contains(old)
        }
    }
}
#endif
