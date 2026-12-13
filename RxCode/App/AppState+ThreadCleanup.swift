import Foundation
import RxCodeCore

enum ThreadCleanupMoveResult: Equatable {
    case moved([ThreadTemporaryFiles.Item])
    case threadBusy
    case threadChanged
}

extension SessionStreamState {
    var blocksThreadCleanup: Bool {
        isStreaming || isLoadingFromDisk || !liveBackgroundTaskIds.isEmpty
    }
}

extension AppState {
    /// Capture live state again after consent. A different stream must never
    /// inherit an outstanding cleanup request, even on the same thread.
    struct CleanupScope {
        let messages: [ChatMessage]
        let end: Date
        let protectedPaths: [String]
        let activeThreads: [[ChatMessage]]

        init?(messages: [ChatMessage], updatedAt: Date?, streaming: Bool = false,
              protectedPaths: [String], activeThreads: [[ChatMessage]]) {
            guard let last = messages.last else { return nil }
            self.messages = messages
            self.end = streaming ? .now : max(updatedAt ?? .distantPast, last.timestamp.addingTimeInterval(last.duration ?? 0))
            self.protectedPaths = protectedPaths
            self.activeThreads = activeThreads
        }

        func items() async -> [ThreadTemporaryFiles.Item] {
            await ThreadTemporaryFiles().candidates(
                messages: messages, through: end, protectedPaths: protectedPaths, activeThreads: activeThreads
            )
        }

        func trash(
            _ items: [ThreadTemporaryFiles.Item],
            canMove: (@MainActor @Sendable () -> Bool)? = nil
        ) async -> [ThreadTemporaryFiles.Item] {
            await ThreadTemporaryFiles().moveToTrash(
                items, messages: messages, through: end, protectedPaths: protectedPaths,
                activeThreads: activeThreads, canMove: canMove
            )
        }

        func delete(_ items: [ThreadTemporaryFiles.Item]) async -> [ThreadTemporaryFiles.Item] {
            await ThreadTemporaryFiles().delete(
                items, messages: messages, through: end, protectedPaths: protectedPaths, activeThreads: activeThreads
            )
        }
    }

    func cleanupScope(for sessionKey: String, requestingStream: UUID? = nil) -> CleanupScope? {
        let id = resolveCurrentSessionId(sessionKey)
        guard let state = sessionStates[id], !state.isLoadingFromDisk, state.liveBackgroundTaskIds.isEmpty,
              state.isStreaming == (requestingStream != nil),
              requestingStream == nil || state.activeStreamId == requestingStream else { return nil }
        let summary = allSessionSummaries.first { $0.id == id }
        let paths = projects.map(\.path) + allSessionSummaries.compactMap(\.worktreePath)
            + sessionStates.values.compactMap(\.worktreePath)
        let active = sessionStates.compactMap { key, other in
            key != id && other.blocksThreadCleanup ? other.messages : nil
        }
        return CleanupScope(messages: state.messages, updatedAt: summary?.updatedAt, streaming: state.isStreaming,
                            protectedPaths: paths, activeThreads: active)
    }

    func dismissThreadCleanup(for sessionKey: String, itemIDs: Set<String>) {
        let id = resolveCurrentSessionId(sessionKey)
        dismissedThreadCleanupItemIDs[id] = itemIDs
    }

    func dismissThreadCleanup(for sessionKey: String, items: [ThreadTemporaryFiles.Item]) {
        dismissThreadCleanup(for: sessionKey, itemIDs: Set(items.map(\.id)))
    }

    func isThreadCleanupDismissed(for sessionKey: String, itemIDs: Set<String>) -> Bool {
        let id = resolveCurrentSessionId(sessionKey)
        guard let dismissed = dismissedThreadCleanupItemIDs[id] else { return false }
        return dismissed == itemIDs
    }

    func isThreadCleanupDismissed(for sessionKey: String, items: [ThreadTemporaryFiles.Item]) -> Bool {
        isThreadCleanupDismissed(for: sessionKey, itemIDs: Set(items.map(\.id)))
    }

    func threadCleanupRevision(for sessionKey: String) -> Int {
        threadCleanupRevisionBySession[resolveCurrentSessionId(sessionKey)] ?? 0
    }

    func notifyThreadCleanupChanged(for sessionKey: String) {
        let id = resolveCurrentSessionId(sessionKey)
        threadCleanupRevisionBySession[id, default: 0] += 1
    }

    /// Re-verifies that the window still shows the reviewed thread and that the
    /// thread is still eligible before moving any selected items to Trash.
    func confirmThreadCleanupMove(
        _ selection: [ThreadTemporaryFiles.Item],
        for reviewedThreadID: String,
        currentSessionID: String?,
        trash: ((CleanupScope, [ThreadTemporaryFiles.Item]) async -> [ThreadTemporaryFiles.Item])? = nil
    ) async -> ThreadCleanupMoveResult {
        let reviewed = resolveCurrentSessionId(reviewedThreadID)
        guard let currentSessionID, resolveCurrentSessionId(currentSessionID) == reviewed else {
            return .threadChanged
        }
        guard let scope = cleanupScope(for: reviewed) else {
            return .threadBusy
        }
        let moved: [ThreadTemporaryFiles.Item]
        if let trash {
            moved = await trash(scope, selection)
        } else {
            moved = await scope.trash(selection) { [weak self] in
                guard let self else { return false }
                return self.cleanupScope(for: reviewed) != nil
            }
        }
        notifyThreadCleanupChanged(for: reviewed)
        return .moved(moved)
    }
}
