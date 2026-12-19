import Foundation
import RxCodeChatKit
import RxCodeCore

/// Errors surfaced while starting a manual commit turn from a project, briefing,
/// or thread menu.
enum CommitFilesError: LocalizedError {
    case unknownThread
    case unknownProject
    case sendFailed(String)

    var errorDescription: String? {
        switch self {
        case .unknownThread:
            return "Couldn't find the thread to commit."
        case .unknownProject:
            return "Couldn't find the project to commit."
        case .sendFailed(let message):
            return "Couldn't start the commit.\n\n\(message)"
        }
    }
}

extension AppState {
    static let manualCommitLabel = "Commit"

    // MARK: - Commit affordance gating

    /// Whether the thread-level "Commit Files" action should be offered.
    func threadHasFileChanges(sessionId: String) -> Bool {
        threadFileEditPresence[sessionId] != nil
    }

    func threadHasDiffPreview(sessionId: String) -> Bool {
        threadFileEditPresence[sessionId] == .previewable
    }

    func recordThreadFileEdits(sessionId: String, paths: [String]) {
        guard !paths.isEmpty else { return }
        threadStore.legacyShellEditFilters[sessionId]?.recordWrites(paths)
        let previous = threadFileEditPresence[sessionId]
        if previous != .previewable {
            let includesProjectFile = paths.contains { !PlanLogic.isPlanFilePath($0) }
            let presence: ThreadFileEditPresence = includesProjectFile ? .previewable : .planOnly
            if previous != presence {
                threadFileEditPresence[sessionId] = presence
            }
        }
        threadFileEditsRevision &+= 1
    }

    func renameThreadFileEdits(from oldId: String, to newId: String) {
        guard oldId != newId, let previous = threadFileEditPresence.removeValue(forKey: oldId) else { return }
        if threadFileEditPresence[newId] != .previewable {
            threadFileEditPresence[newId] = previous
        }
        threadFileEditsRevision &+= 1
    }

    func removeThreadFileEditsFromIndex(_ ids: Set<String>) {
        var removed = false
        for id in ids where threadFileEditPresence[id] != nil {
            threadFileEditPresence.removeValue(forKey: id)
            removed = true
        }
        if removed {
            threadFileEditsRevision &+= 1
        }
    }

    /// Whether the project-level "Commit All Changes" action should be offered.
    /// Hidden only when the working tree is positively known to be clean; an
    /// unresolved project (no cached entry yet) keeps the action visible so a
    /// not-yet-computed status never hides a valid commit. See `projectGitDirty`.
    func projectHasUncommittedChanges(_ projectId: UUID) -> Bool {
        projectGitDirty[projectId] ?? true
    }

    /// Recompute the working-tree dirty flag for every known project and publish
    /// the result into `projectGitDirty`. Git calls run concurrently so a large
    /// project list doesn't serialize on disk I/O. A failed/`nil` status (not a
    /// repo, transient error) leaves the project "unknown" rather than marking it
    /// clean, so the Commit All action isn't hidden on a hiccup.
    func refreshProjectGitDirty() async {
        let inputs = projects.map { (id: $0.id, path: $0.path) }
        let results = await withTaskGroup(of: (UUID, Bool?).self) { group in
            for input in inputs {
                group.addTask {
                    let status = await GitHelper.run(["status", "--porcelain"], at: input.path)
                    let dirty = status.map {
                        !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    }
                    return (input.id, dirty)
                }
            }
            var collected: [UUID: Bool] = [:]
            for await (id, dirty) in group {
                if let dirty { collected[id] = dirty }
            }
            return collected
        }
        projectGitDirty = results
    }

    /// Send a commit-only follow-up into the selected thread. The prompt names
    /// the files recorded for that thread so the agent can avoid staging
    /// unrelated work.
    @discardableResult
    func commitFilesForThread(sessionId: String) async throws -> String {
        guard let summary = allSessionSummaries.first(where: { $0.id == sessionId })
            ?? threadStore.fetch(id: sessionId)?.toSummary() else {
            throw CommitFilesError.unknownThread
        }
        guard projects.contains(where: { $0.id == summary.projectId }) else {
            throw CommitFilesError.unknownProject
        }

        let editSummaries = threadStore.visibleFileEdits(sessionId: sessionId).map { $0.toSummary() }
        var seen = Set<String>()
        var changedFiles: [String] = []
        var deletedFiles: [String] = []
        var interleavedFiles: [String] = []
        for edit in editSummaries where seen.insert(edit.path).inserted {
            changedFiles.append(edit.path)
            if edit.isDeleted {
                deletedFiles.append(edit.path)
            }
            if edit.hasExternalInterleaving || edit.isAmbiguous {
                interleavedFiles.append(edit.path)
            }
        }

        let result = try await sendCrossProject(
            projectId: nil,
            threadId: sessionId,
            prompt: Self.threadCommitPrompt(
                changedFiles: changedFiles,
                deletedFiles: deletedFiles,
                interleavedFiles: interleavedFiles
            ),
            permissionMode: .auto,
            waitForResponse: false,
            timeoutSeconds: 600,
            setupKind: HookSetupKind.commitPush
        )
        if let error = result.error { throw CommitFilesError.sendFailed(error) }
        return result.threadId
    }

    /// Start a commit-only thread for all current uncommitted project changes.
    /// Used by project rows and briefing cards.
    @discardableResult
    func commitAllChangesForProject(project: Project) async throws -> String {
        let result = try await sendCrossProject(
            projectId: project.id,
            threadId: nil,
            prompt: Self.projectCommitPrompt(projectName: project.name),
            permissionMode: .auto,
            waitForResponse: false,
            timeoutSeconds: 600,
            threadLabel: Self.manualCommitLabel,
            skipHooks: true,
            setupKind: HookSetupKind.commitPush
        )
        if let error = result.error { throw CommitFilesError.sendFailed(error) }
        return result.threadId
    }

    static func threadCommitPrompt(
        changedFiles: [String],
        deletedFiles: [String] = [],
        interleavedFiles: [String] = []
    ) -> String {
        let deletedSet = Set(deletedFiles)
        let interleavedSet = Set(interleavedFiles)
        let fileList = changedFiles.isEmpty
            ? "(no recorded file edits — inspect this thread and the working tree, then commit only the files that belong to this thread)"
            : changedFiles.map { path in
                var tags: [String] = []
                if deletedSet.contains(path) { tags.append("deleted") }
                if interleavedSet.contains(path) { tags.append("concurrent edits — stage only this thread's hunks") }
                let suffix = tags.isEmpty ? "" : " (\(tags.joined(separator: ", ")))"
                return "- \(path)\(suffix)"
            }.joined(separator: "\n")

        return """
        Commit the files changed by this thread.

        Files changed by this thread:
        \(fileList)

        Steps:
        1. Inspect `git status` and the relevant diffs.
        2. Stage only the changes that belong to this thread (including staging deletions for any deleted files, and avoiding unrelated hunks if another concurrent thread touched the same file). Do not stage unrelated project changes.
        3. Create a local commit with a clear Conventional Commit message.
        4. Report the commit hash and the files committed.

        Do not push the commit unless the user explicitly asks for a push.
        Do not make further code changes beyond what is needed to commit these files.
        """
    }

    static func projectCommitPrompt(projectName: String) -> String {
        """
        Commit all current uncommitted changes for project `\(projectName)`.

        Steps:
        1. Inspect `git status` and the relevant diffs.
        2. Stage all modified, deleted, and untracked files that belong to the current project change set.
        3. Create a local commit with a clear Conventional Commit message.
        4. Report the commit hash and the files committed.

        If there are no uncommitted changes, report that clearly and do not create an empty commit.
        Do not push the commit unless the user explicitly asks for a push.
        Do not make further code changes beyond what is needed to commit the current changes.
        """
    }
}
