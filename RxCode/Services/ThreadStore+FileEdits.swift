import Foundation
import os
import SwiftData
import RxCodeChatKit
import RxCodeCore

nonisolated enum ThreadFileEditPresence: Sendable {
    case planOnly
    case previewable
}

/// Value snapshots are the only edit data passed between the stream and the writer.
nonisolated struct PendingFileEdit: Sendable {
    let path: String
    let hunks: [PreviewFile.EditHunk]
    let containsWrite: Bool
    let originalContent: String?
    let modifiedContent: String?
    let stepBeforeContent: String?
    let isDeleted: Bool
    let isAmbiguous: Bool
}

/// Serialize read/modify/write across shell and structured tools in this workspace.
/// Create each context on the writer's executor and release its snapshots after saving.
actor ThreadFileEditWriter {
    private let container: ModelContainer

    init(container: ModelContainer) {
        self.container = container
    }

    nonisolated struct RecordedChanges: Sendable {
        let edits: [WorkspaceDetectedEdit]
        let savedPaths: [String]
        let fileCount: Int?
        let toolInput: JSONValue?
    }

    func recordDetected(
        _ detected: [WorkspaceDetectedEdit], sessionId: String, shellToolId: String?
    ) -> RecordedChanges? {
        let visibleEdits = detected.filter { !PlanLogic.isPlanFilePath($0.path) }
        guard !visibleEdits.isEmpty else { return nil }

        let edits = visibleEdits.map { edit in
            PendingFileEdit(
                path: edit.path, hunks: edit.hunks, containsWrite: edit.kind == .created,
                originalContent: edit.beforeContent, modifiedContent: edit.afterContent ?? (edit.kind == .deleted ? "" : nil),
                stepBeforeContent: edit.beforeContent, isDeleted: edit.kind == .deleted,
                isAmbiguous: edit.chatChange.isAmbiguous
            )
        }
        let chatChanges = shellToolId != nil ? visibleEdits.map(\.chatChange) : []
        let saved: (paths: [String], count: Int?)
        do {
            saved = try record(edits, sessionId: sessionId, toolCallId: shellToolId, changes: chatChanges)
        } catch {
            Logger(subsystem: "com.claudework", category: "ThreadStore")
                .error("Saving detected file edits failed: \(error.localizedDescription)")
            saved = ([], nil)
        }
        return RecordedChanges(
            edits: visibleEdits, savedPaths: saved.paths, fileCount: saved.count,
            toolInput: shellToolId == nil ? nil : .array(chatChanges.map { $0.toJSONValue() })
        )
    }

    func record(
        _ edits: [PendingFileEdit], sessionId: String,
        toolCallId: String? = nil, changes: [DetectedShellFileChange] = []
    ) throws -> (paths: [String], count: Int?) {
        assert(!Thread.isMainThread)
        let context = ModelContext(container)
        let paths = try Self.append(edits, sessionId: sessionId, in: context)
        if let toolCallId, !changes.isEmpty {
            try Self.upsertChanges(changes, sessionId: sessionId, toolCallId: toolCallId, in: context)
        }
        if context.hasChanges { try context.save() }
        // Older stores can still require a scan for the mobile file count.
        let descriptor = FetchDescriptor<ThreadFileEdit>(predicate: #Predicate { $0.sessionId == sessionId })
        return (paths, try? context.fetchCount(descriptor))
    }

    /// Bound the number of SQLite parameters, while saving the entire tool result once.
    nonisolated static func append(
        _ edits: [PendingFileEdit], sessionId: String, in context: ModelContext
    ) throws -> [String] {
        let valid = edits.filter { !$0.hunks.isEmpty || $0.isDeleted }
        let paths = valid.map(\.path)
        var rows: [String: ThreadFileEdit] = [:]
        let batchSize = 256
        for start in stride(from: 0, to: paths.count, by: batchSize) {
            let batch = Array(paths[start..<min(start + batchSize, paths.count)])
            let descriptor = FetchDescriptor<ThreadFileEdit>(predicate: #Predicate {
                $0.sessionId == sessionId && batch.contains($0.path)
            })
            for row in try context.fetch(descriptor) { rows[row.path] = row }
        }

        for edit in valid {
            let name = (edit.path as NSString).lastPathComponent
            if let row = rows[edit.path] {
                if let previous = row.modifiedContent, let before = edit.stepBeforeContent, previous != before {
                    row.hasExternalInterleaving = true
                }
                row.append(hunks: edit.hunks, containsWrite: edit.containsWrite)
                row.name = name
                if row.originalContent == nil { row.originalContent = edit.originalContent }
                row.modifiedContent = edit.modifiedContent
                row.isDeleted = edit.isDeleted
                if edit.isAmbiguous { row.isAmbiguous = true }
            } else {
                let row = ThreadFileEdit(
                    sessionId: sessionId, path: edit.path, name: name, hunks: edit.hunks,
                    containsWrite: edit.containsWrite, originalContent: edit.originalContent,
                    modifiedContent: edit.modifiedContent, isDeleted: edit.isDeleted ? true : nil,
                    isAmbiguous: edit.isAmbiguous ? true : nil
                )
                context.insert(row)
                rows[edit.path] = row
            }
        }
        return paths
    }

    nonisolated static func upsertChanges(
        _ changes: [DetectedShellFileChange], sessionId: String, toolCallId: String, in context: ModelContext
    ) throws {
        var descriptor = FetchDescriptor<ToolDetectedChangeRecord>(
            predicate: #Predicate { $0.sessionId == sessionId && $0.toolCallId == toolCallId }
        )
        descriptor.fetchLimit = 1
        if let existing = try context.fetch(descriptor).first {
            existing.changes = changes
        } else {
            context.insert(ToolDetectedChangeRecord(sessionId: sessionId, toolCallId: toolCallId, changes: changes))
        }
    }
}

// MARK: - Thread File Edits & Detected Shell Changes

@MainActor
extension ThreadStore {

    // MARK: - Thread File Edits

    nonisolated static func fileEditsDescriptor(
        sessionId: String, paths: Set<String>? = nil
    ) -> FetchDescriptor<ThreadFileEdit> {
        var descriptor = FetchDescriptor<ThreadFileEdit>(
            predicate: #Predicate { $0.sessionId == sessionId },
            sortBy: [SortDescriptor(\.firstEditedAt, order: .forward)]
        )
        if let paths, paths.count <= 256 {
            let selected = Array(paths)
            descriptor.predicate = #Predicate { $0.sessionId == sessionId && selected.contains($0.path) }
        }
        return descriptor
    }

    func fetchFileEdits(sessionId: String) -> [ThreadFileEdit] {
        (try? context.fetch(Self.fileEditsDescriptor(sessionId: sessionId))) ?? []
    }

    /// Number of distinct files this session recorded edits to. There is one row
    /// per `(sessionId, path)`, so a row count equals the distinct-file count —
    /// a cheap query (no content loaded) used to gate the "Commit Files" action.
    func fileEditCount(sessionId: String) -> Int {
        let descriptor = FetchDescriptor<ThreadFileEdit>(
            predicate: #Predicate { $0.sessionId == sessionId }
        )
        return (try? context.fetchCount(descriptor)) ?? 0
    }

    /// Reads the fields that determine sidebar badges and commit availability.
    static nonisolated func fileEditPresence(in context: ModelContext) -> [String: ThreadFileEditPresence] {
        var descriptor = FetchDescriptor<ThreadFileEdit>()
        descriptor.propertiesToFetch = [\.sessionId, \.path]
        let rows = (try? context.fetch(descriptor)) ?? []
        return rows.reduce(into: [:]) { index, row in
            let sessionId = row.sessionId
            guard index[sessionId] != .previewable else { return }
            index[sessionId] = PlanLogic.isPlanFilePath(row.path) ? .planOnly : .previewable
        }
    }

    /// Edited-file count for every session, in a single query.
    static nonisolated func fileEditCountsBySession(in context: ModelContext) -> [String: Int] {
        var descriptor = FetchDescriptor<ThreadFileEdit>()
        descriptor.propertiesToFetch = [\ThreadFileEdit.sessionId]
        let rows = (try? context.fetch(descriptor)) ?? []
        return rows.reduce(into: [:]) { result, row in
            result[row.sessionId, default: 0] += 1
        }
    }

    /// Append edit hunks to the file's row for this session, creating the row if it
    /// does not yet exist. Hunks are aggregated across turns; `containsWrite` becomes
    /// sticky once any Write or file-creation step contributes.
    ///
    /// When `stepBeforeContent` is supplied and differs from the previously recorded
    /// `modifiedContent`, another thread or external editor modified the file in
    /// between turns, so `hasExternalInterleaving` is marked true to isolate hunks.
    @discardableResult
    func appendFileEdit(
        sessionId: String,
        path: String,
        hunks: [PreviewFile.EditHunk],
        containsWrite: Bool,
        originalContent: String? = nil,
        modifiedContent: String? = nil,
        stepBeforeContent: String? = nil,
        isDeleted: Bool = false,
        isAmbiguous: Bool = false
    ) -> Bool {
        let edit = PendingFileEdit(
            path: path, hunks: hunks, containsWrite: containsWrite, originalContent: originalContent,
            modifiedContent: modifiedContent, stepBeforeContent: stepBeforeContent,
            isDeleted: isDeleted, isAmbiguous: isAmbiguous
        )
        do {
            let paths = try ThreadFileEditWriter.append([edit], sessionId: sessionId, in: context)
            save()
            legacyShellEditFilters[sessionId]?.recordWrites(paths)
            return !paths.isEmpty
        } catch {
            logger.error("File edit lookup failed: \(error.localizedDescription)")
            return false
        }
    }

    func renameEditRecords(from oldId: String, to newId: String) {
        renameFileEdits(from: oldId, to: newId)
        renameDetectedToolChanges(from: oldId, to: newId)
    }

    func deleteEditRecords(sessionId: String?) {
        if let sessionId {
            deleteFileEditRows(sessionId: sessionId)
            deleteDetectedToolChangeRows(sessionId: sessionId)
            return
        }

        // A full reset also removes records whose thread no longer exists.
        let edits = (try? context.fetch(FetchDescriptor<ThreadFileEdit>())) ?? []
        let changes = (try? context.fetch(FetchDescriptor<ToolDetectedChangeRecord>())) ?? []
        for row in edits { context.delete(row) }
        for row in changes { context.delete(row) }
    }

    func renameFileEdits(from oldId: String, to newId: String) {
        guard oldId != newId else { return }
        let rows = fetchFileEdits(sessionId: oldId)
        guard !rows.isEmpty else { return }
        let destination = Dictionary(fetchFileEdits(sessionId: newId).map { ($0.path, $0) },
                                     uniquingKeysWith: { first, _ in first })
        for row in rows {
            if let existing = destination[row.path] {
                existing.append(hunks: row.hunks, containsWrite: row.containsWrite)
                if existing.originalContent == nil {
                    existing.originalContent = row.originalContent
                }
                if row.modifiedContent != nil {
                    existing.modifiedContent = row.modifiedContent
                }
                if row.hasExternalInterleaving == true {
                    existing.hasExternalInterleaving = true
                }
                existing.isDeleted = row.isDeleted
                if row.isAmbiguous == true {
                    existing.isAmbiguous = true
                }
                context.delete(row)
            } else {
                row.sessionId = newId
            }
        }
    }

    func deleteFileEdits(sessionId: String) {
        deleteFileEditRows(sessionId: sessionId)
        save()
    }

    func deleteFileEditRows(sessionId: String) {
        for row in fetchFileEdits(sessionId: sessionId) { context.delete(row) }
    }

    // MARK: - Per-Tool Detected Shell Changes (CLI Reload Sidecar)

    private func fetchDetectedToolChange(sessionId: String, toolCallId: String) -> ToolDetectedChangeRecord? {
        var descriptor = FetchDescriptor<ToolDetectedChangeRecord>(
            predicate: #Predicate { $0.sessionId == sessionId && $0.toolCallId == toolCallId }
        )
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first
    }

    func upsertDetectedToolChanges(
        sessionId: String,
        toolCallId: String,
        changes: [DetectedShellFileChange]
    ) {
        guard !changes.isEmpty else { return }
        do {
            try ThreadFileEditWriter.upsertChanges(changes, sessionId: sessionId, toolCallId: toolCallId, in: context)
            save()
        } catch {
            logger.error("Detected tool change lookup failed: \(error.localizedDescription)")
        }
    }

    func loadDetectedToolChanges(
        sessionId: String, messages: [ChatMessage]? = nil
    ) -> [String: [DetectedShellFileChange]] {
        var descriptor = FetchDescriptor<ToolDetectedChangeRecord>(
            predicate: #Predicate { $0.sessionId == sessionId }
        )
        // A legacy sidecar can duplicate many megabytes of already decoded tool input.
        if messages != nil { descriptor.propertiesToFetch = [\.toolCallId, \.updatedAt] }
        let rows = (try? context.fetch(descriptor)) ?? []
        let sidecarIDs = Set(rows.map(\.toolCallId))
        var map: [String: [DetectedShellFileChange]] = [:]
        var calls: [String: ToolCall] = [:]
        for message in messages ?? [] where message.role == .assistant {
            for block in message.blocks {
                if let call = block.toolCall,
                   sidecarIDs.contains(call.id) || call.input[ToolCall.detectedFileChangesInputKey] != nil {
                    calls[call.id] = call
                }
            }
        }
        var filter = legacyShellEditFilters[sessionId] ?? .init()
        for row in rows {
            let id = row.toolCallId
            let call = calls.removeValue(forKey: id)
            if messages != nil, call == nil { continue }
            if let call {
                let previous = filter.batches.removeValue(forKey: id)
                if let previous, previous.date == row.updatedAt,
                   call.input[ToolCall.detectedFileChangesInputKey] == nil,
                   LegacyShellEditFilter.isCandidate(call, count: previous.paths.count) {
                    filter.batches[id] = previous
                    map[id] = []
                    continue
                }
                if previous == nil || previous?.date == row.updatedAt,
                   let paths = LegacyShellEditFilter.invalidCreationPaths(in: call) {
                    filter.batches[id] = .init(date: row.updatedAt, paths: paths)
                    map[id] = []
                    continue
                }
            }
            let decoded = row.changes
            if let call, LegacyShellEditFilter.isCandidate(call, count: decoded.count),
               decoded.allSatisfy({ $0.kind == .created }) {
                filter.batches[id] = .init(date: row.updatedAt, paths: Set(decoded.map(\.path)))
                map[id] = []
            } else if !decoded.isEmpty {
                map[id] = decoded
            }
        }
        // A failed sidecar save can leave only the inline annotation. Clear that
        // annotation without guessing which aggregate rows it might have produced.
        for (id, call) in calls where LegacyShellEditFilter.invalidCreationPaths(in: call) != nil {
            map[id] = []
        }
        if legacyShellEditFilters[sessionId]?.batches.mapValues(\.date) != filter.batches.mapValues(\.date) {
            filter.visiblePaths = nil
        }
        legacyShellEditFilters[sessionId] = filter.batches.isEmpty ? nil : filter
        return map
    }

    func renameDetectedToolChanges(from oldId: String, to newId: String) {
        guard oldId != newId else { return }
        let descriptor = FetchDescriptor<ToolDetectedChangeRecord>(
            predicate: #Predicate { $0.sessionId == oldId }
        )
        let rows = (try? context.fetch(descriptor)) ?? []
        for row in rows {
            if let existing = fetchDetectedToolChange(sessionId: newId, toolCallId: row.toolCallId) {
                existing.changes = row.changes
                context.delete(row)
            } else {
                row.sessionId = newId
            }
        }
    }

    func deleteDetectedToolChangeRows(sessionId: String) {
        let descriptor = FetchDescriptor<ToolDetectedChangeRecord>(
            predicate: #Predicate { $0.sessionId == sessionId }
        )
        let rows = (try? context.fetch(descriptor)) ?? []
        for row in rows { context.delete(row) }
    }
}

/// Older trackers could attribute an entire untracked baseline to a read-only
/// command. Keep this correction local to the loaded transcript and its previews.
nonisolated struct LegacyShellEditFilter: Sendable {
    struct Batch: Sendable {
        let date: Date
        let paths: Set<String>
    }
    var batches: [String: Batch] = [:]
    var visiblePaths: Set<String>?
    var recentWrites: Set<String> = []

    mutating func recordWrites(_ paths: [String]) {
        if visiblePaths == nil {
            recentWrites.formUnion(paths)
        } else {
            visiblePaths?.formUnion(paths)
        }
    }

    mutating func merge(_ other: Self) {
        visiblePaths = nil
        recentWrites.formUnion(other.recentWrites)
        batches.merge(other.batches) { current, incoming in current.date > incoming.date ? current : incoming }
    }

    static func isCandidate(_ call: ToolCall, count: Int) -> Bool {
        guard count >= 100, call.isShellExecutionTool, let command = call.shellCommandInvocation,
              !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return ShellCommandClassifier.classify(command) == .readOnly
    }

    static func invalidCreationPaths(in call: ToolCall) -> Set<String>? {
        guard let entries = call.input[ToolCall.detectedFileChangesInputKey]?.arrayValue,
              isCandidate(call, count: entries.count) else { return nil }
        var paths: Set<String> = []
        for entry in entries {
            guard let fields = entry.objectValue, fields["kind"]?.stringValue == DetectedFileChangeKind.created.rawValue,
                  let path = fields["path"]?.stringValue, !path.isEmpty else { return nil }
            paths.insert(path)
        }
        return paths
    }

    func excludes(_ row: ThreadFileEdit) -> Bool {
        guard batches.values.contains(where: { $0.paths.contains(row.path) && row.updatedAt <= $0.date }) else {
            return false
        }
        if let visiblePaths { return !visiblePaths.contains(row.path) }
        guard row.containsWrite, row.originalContent == nil, row.hasExternalInterleaving != true else { return false }
        // A single creation left isDeleted nil. Overlapping scans sometimes
        // appended the identical full-file creation twice before the sidecar saved.
        let deleted: Bool? = row.isDeleted
        guard let deleted else { return true }
        guard !deleted, let content = row.modifiedContent else { return false }
        let hunks = row.hunks
        guard hunks.count > 1, let first = hunks.first, first.oldString.isEmpty,
              first.newString == content || first.newString + "\n" == content else { return false }
        return hunks.dropFirst().allSatisfy { $0 == first }
    }

    func visiblePaths(sessionId: String, in context: ModelContext) throws -> Set<String> {
        if let visiblePaths { return visiblePaths }
        let rows = try context.fetch(ThreadStore.fileEditsDescriptor(sessionId: sessionId))
        return Set(rows.lazy.filter { !excludes($0) }.map(\.path))
    }
}

extension ThreadStore {
    /// An affected session may have thousands of duplicate hunks. Resolve them
    /// once on the reader, keeping synchronous status broadcasts free of decoding.
    func resolveLegacyEditPaths(sessionId: String) async -> Set<String>? {
        guard let filter = legacyShellEditFilters[sessionId] else { return nil }
        let paths = await ThreadStoreReader(container: container).read { context in
            try? filter.visiblePaths(sessionId: sessionId, in: context)
        }
        guard var resolved = paths, let current = legacyShellEditFilters[sessionId],
              current.batches.mapValues(\.date) == filter.batches.mapValues(\.date) else { return nil }
        if let cached = current.visiblePaths { return cached }
        resolved.formUnion(current.recentWrites)
        legacyShellEditFilters[sessionId]?.visiblePaths = resolved
        legacyShellEditFilters[sessionId]?.recentWrites = []
        return resolved
    }

    func visibleFileEditCount(sessionId: String, savedCount: Int? = nil) -> Int? {
        if let filter = legacyShellEditFilters[sessionId] { return filter.visiblePaths?.count }
        return savedCount ?? fileEditCount(sessionId: sessionId)
    }

    func visibleFileEdits(sessionId: String) -> [ThreadFileEdit] {
        guard let filter = legacyShellEditFilters[sessionId] else { return fetchFileEdits(sessionId: sessionId) }
        if filter.visiblePaths?.isEmpty == true { return [] }
        let descriptor = Self.fileEditsDescriptor(sessionId: sessionId, paths: filter.visiblePaths)
        return ((try? context.fetch(descriptor)) ?? []).filter { !filter.excludes($0) }
    }
}
