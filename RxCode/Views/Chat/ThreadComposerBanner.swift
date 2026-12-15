import RxCodeChatKit
import RxCodeCore
import SwiftUI

/// Shared above-input status banner for the current thread's file edits and
/// reviewable temporary files. Shares a single card when both are visible and
/// keeps both review sheets attached even if the triggering control hides.
struct ThreadComposerBanner: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState

    @State private var reconnectNeeded = false
    private let catalog = ExtensionCatalogController.shared

    @State private var diffChanges: LoadedDiffChanges?
    @State private var presentedDiffThread: PresentedDiffThread?

    @State private var loadedCleanup: LoadedCleanup?
    @State private var latestCleanupRequestID = UUID()
    @State private var presentedCleanupReview: PresentedCleanupReview?
    @State private var reviewEndNonce = 0

    private struct PresentedDiffThread: Identifiable {
        let id: String
    }

    private struct LoadedDiffChanges {
        let sessionId: String
        let fileCount: Int
        var stat: (added: Int, removed: Int) = (0, 0)
    }

    private struct PresentedCleanupReview: Identifiable {
        let id = UUID()
        let threadID: String
        let items: [ThreadTemporaryFiles.Item]
    }

    private struct LoadedCleanup {
        let threadID: String
        let items: [ThreadTemporaryFiles.Item]
        let itemIDs: Set<String>
        var totalBytes: Int64?
    }

    private struct CleanupCheckKey: Equatable {
        let threadID: String?
        let lastMessageID: UUID?
        let hasMessages: Bool
        let isBusy: Bool
        let revision: Int
        let reviewEndNonce: Int
    }

    private var diffLoadID: ThreadFileEditsLoadID {
        appState.threadFileEditsLoadID(sessionId: windowState.currentSessionId ?? windowState.newSessionKey)
    }

    private var canonicalThreadID: String? {
        windowState.currentSessionId.map(appState.resolveCurrentSessionId)
    }

    private var threadActivity: SessionActivity? {
        canonicalThreadID.flatMap { appState.sessionActivity[$0] }
    }

    private var cleanupCheckKey: CleanupCheckKey {
        let id = canonicalThreadID
        let activity = id.flatMap { appState.sessionActivity[$0] }
        let isBusy = activity.map { $0.isStreaming || $0.isLoadingFromDisk || $0.hasBackgroundTasks } ?? false
        return CleanupCheckKey(
            threadID: id,
            lastMessageID: activity?.lastMessageId,
            hasMessages: activity?.hasMessages ?? false,
            isBusy: isBusy,
            revision: id.map { appState.threadCleanupRevision(for: $0) } ?? 0,
            reviewEndNonce: reviewEndNonce
        )
    }

    private var visibleDiff: LoadedDiffChanges? {
        guard let diffChanges,
              diffChanges.sessionId == diffLoadID.sessionId,
              diffChanges.fileCount > 0 else {
            return nil
        }
        return diffChanges
    }

    private var visibleCleanup: LoadedCleanup? {
        guard let threadID = canonicalThreadID,
              let activity = threadActivity,
              activity.hasMessages,
              !activity.isStreaming,
              !activity.isLoadingFromDisk,
              !activity.hasBackgroundTasks,
              let loadedCleanup,
              loadedCleanup.threadID == threadID,
              !loadedCleanup.items.isEmpty,
              !appState.isThreadCleanupDismissed(for: threadID, itemIDs: loadedCleanup.itemIDs) else {
            return nil
        }
        return loadedCleanup
    }

    var body: some View {
        let diff = visibleDiff.map { changes in
            ThreadComposerBannerCard.DiffSummary(
                fileCount: changes.fileCount,
                added: changes.stat.added,
                removed: changes.stat.removed,
                onOpen: { presentedDiffThread = PresentedDiffThread(id: diffLoadID.sessionId) }
            )
        }
        let cleanup = visibleCleanup.map { found in
            ThreadComposerBannerCard.CleanupSummary(
                itemCount: found.items.count,
                totalBytes: found.totalBytes,
                onReview: {
                    presentedCleanupReview = PresentedCleanupReview(
                        threadID: found.threadID,
                        items: found.items
                    )
                },
                onDismiss: {
                    appState.dismissThreadCleanup(for: found.threadID, itemIDs: found.itemIDs)
                }
            )
        }

        // Keep a mounted host so tasks and sheets stay alive even when the banner hides.
        let key = canonicalThreadID ?? windowState.newSessionKey
        VStack(spacing: 6) {
            if let job = catalog.jobs[key] ?? catalog.jobs.values.first(where: { appState.resolveCurrentSessionId($0.session) == key }) {
                ExtensionRenderBanner(composition: job.composition, percent: job.progress, message: job.message,
                                      file: job.result, running: job.running, cancel: { job.cancel() },
                                      dismiss: { catalog.dismissJob(job.session) })
            }
            if reconnectNeeded {
                HStack {
                    Text("Extension tools changed. Reconnect if your agent still shows the old list.")
                    Spacer()
                    Button("Reconnect") {
                        Task {
                            await appState.releaseIDESession(sessionKey: key)
                            reconnectNeeded = false
                        }
                    }.disabled(threadActivity?.isStreaming == true)
                    Button("Dismiss", systemImage: "xmark") { reconnectNeeded = false }.labelsHidden()
                }.padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            }
            if diff != nil || cleanup != nil {
                ThreadComposerBannerCard(diff: diff, cleanup: cleanup)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onChange(of: catalog.toolRevision) { _, _ in
            reconnectNeeded = canonicalThreadID != nil && appState.ideAgentProvider(for: key) != .localAgent
        }
        .sheet(item: $presentedDiffThread) { thread in
            ThisThreadDiffView(sessionId: thread.id)
        }
        .sheet(item: $presentedCleanupReview, onDismiss: { reviewEndNonce += 1 }) { review in
            ThreadCleanupSheet(items: review.items) { selection in
                await appState.confirmThreadCleanupDeletion(
                    selection,
                    for: review.threadID,
                    currentSessionID: windowState.currentSessionId
                )
            } close: {
                if presentedCleanupReview?.id == review.id { presentedCleanupReview = nil }
            }
        }
        .onChange(of: canonicalThreadID) { _, newThreadID in
            if let review = presentedCleanupReview, review.threadID != newThreadID {
                presentedCleanupReview = nil
            }
        }
        .task(id: diffLoadID) {
            let key = diffLoadID
            let summaries = await appState.loadThreadDiffPreview(key)
            guard !Task.isCancelled, diffLoadID == key else { return }
            let currentStat = diffChanges?.sessionId == key.sessionId ? diffChanges?.stat : nil
            diffChanges = LoadedDiffChanges(
                sessionId: key.sessionId,
                fileCount: summaries.count,
                stat: currentStat ?? (0, 0)
            )
            guard !summaries.isEmpty else { return }
            let stat = await ThreadDiffBanner.computeStat(summaries)
            guard !Task.isCancelled, diffLoadID == key else { return }
            diffChanges?.stat = stat
        }
        .task(id: cleanupCheckKey) {
            await refreshCleanup(for: cleanupCheckKey)
        }
    }

    private func refreshCleanup(for key: CleanupCheckKey) async {
        let requestID = UUID()
        latestCleanupRequestID = requestID

        guard let threadID = key.threadID, key.hasMessages, !key.isBusy else {
            loadedCleanup = nil
            return
        }

        if loadedCleanup?.threadID != threadID {
            loadedCleanup = nil
        }

        guard let scope = appState.cleanupScope(for: threadID) else {
            loadedCleanup = nil
            return
        }

        let found = await scope.items()
        guard !Task.isCancelled,
              latestCleanupRequestID == requestID,
              canonicalThreadID == threadID,
              appState.cleanupScope(for: threadID) != nil else {
            return
        }

        let itemIDs = Set(found.map(\.id))
        let preservedBytes = (loadedCleanup?.threadID == threadID && loadedCleanup?.itemIDs == itemIDs)
            ? loadedCleanup?.totalBytes
            : nil
        loadedCleanup = LoadedCleanup(
            threadID: threadID,
            items: found,
            itemIDs: itemIDs,
            totalBytes: preservedBytes
        )

        guard !found.isEmpty,
              !appState.isThreadCleanupDismissed(for: threadID, itemIDs: itemIDs) else {
            return
        }

        var total: Int64 = 0
        for item in found {
            guard !Task.isCancelled, latestCleanupRequestID == requestID else { return }
            guard let bytes = await item.allocatedBytes() else { return }
            total += bytes
        }

        guard !Task.isCancelled,
              latestCleanupRequestID == requestID,
              canonicalThreadID == threadID,
              appState.cleanupScope(for: threadID) != nil,
              loadedCleanup?.threadID == threadID,
              loadedCleanup?.itemIDs == itemIDs else {
            return
        }
        loadedCleanup?.totalBytes = total
    }
}

/// Pure presentation card for the above-input diff and temporary-file cleanup
/// controls. Adapts at narrow widths by dropping optional size first, then
/// wrapping cleanup controls below the diff summary.
struct ThreadComposerBannerCard: View {
    struct DiffSummary {
        let fileCount: Int
        let added: Int
        let removed: Int
        let onOpen: () -> Void
    }

    struct CleanupSummary {
        let itemCount: Int
        let totalBytes: Int64?
        let onReview: () -> Void
        let onDismiss: () -> Void

        var formattedTotalSize: String? {
            totalBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        }
    }

    let diff: DiffSummary?
    let cleanup: CleanupSummary?
    var horizontalInset: CGFloat = 16

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusLarge)
        Group {
            if let diff, let cleanup {
                sharedContent(diff: diff, cleanup: cleanup)
            } else if let diff {
                DiffActionButton(summary: diff, expandsSpacer: true, fixedTextWidth: false)
            } else if let cleanup {
                standaloneCleanupContent(cleanup: cleanup)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(ClaudeTheme.surfaceElevated))
        .overlay(shape.strokeBorder(ClaudeTheme.borderSubtle.opacity(0.65), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .padding(.horizontal, horizontalInset)
        .padding(.bottom, 6)
    }

    @ViewBuilder
    private func sharedContent(diff: DiffSummary, cleanup: CleanupSummary) -> some View {
        ViewThatFits(in: .horizontal) {
            if cleanup.formattedTotalSize != nil {
                HStack(spacing: 10) {
                    DiffActionButton(summary: diff, expandsSpacer: false, fixedTextWidth: true)
                    Spacer(minLength: 8)
                    verticalSeparator
                    CleanupReviewActionButton(summary: cleanup, includeSize: true, expandsSpacer: false, fixedTextWidth: true)
                    CleanupDismissActionButton(action: cleanup.onDismiss)
                }
            }

            HStack(spacing: 10) {
                DiffActionButton(summary: diff, expandsSpacer: false, fixedTextWidth: true)
                Spacer(minLength: 8)
                verticalSeparator
                CleanupReviewActionButton(summary: cleanup, includeSize: false, expandsSpacer: false, fixedTextWidth: true)
                CleanupDismissActionButton(action: cleanup.onDismiss)
            }

            VStack(alignment: .leading, spacing: 8) {
                DiffActionButton(summary: diff, expandsSpacer: true, fixedTextWidth: false)
                Rectangle()
                    .fill(ClaudeTheme.borderSubtle.opacity(0.6))
                    .frame(height: 1)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        CleanupReviewActionButton(summary: cleanup, includeSize: false, expandsSpacer: true, fixedTextWidth: true)
                        CleanupDismissActionButton(action: cleanup.onDismiss)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        CleanupReviewActionButton(summary: cleanup, includeSize: false, expandsSpacer: true, fixedTextWidth: false)
                        HStack {
                            Spacer(minLength: 0)
                            CleanupDismissActionButton(action: cleanup.onDismiss)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func standaloneCleanupContent(cleanup: CleanupSummary) -> some View {
        ViewThatFits(in: .horizontal) {
            if cleanup.formattedTotalSize != nil {
                HStack(spacing: 8) {
                    CleanupReviewActionButton(summary: cleanup, includeSize: true, expandsSpacer: true, fixedTextWidth: true)
                    CleanupDismissActionButton(action: cleanup.onDismiss)
                }
            }

            HStack(spacing: 8) {
                CleanupReviewActionButton(summary: cleanup, includeSize: false, expandsSpacer: true, fixedTextWidth: true)
                CleanupDismissActionButton(action: cleanup.onDismiss)
            }

            VStack(alignment: .leading, spacing: 6) {
                CleanupReviewActionButton(summary: cleanup, includeSize: false, expandsSpacer: true, fixedTextWidth: false)
                HStack {
                    Spacer(minLength: 0)
                    CleanupDismissActionButton(action: cleanup.onDismiss)
                }
            }
        }
    }

    private var verticalSeparator: some View {
        Rectangle()
            .fill(ClaudeTheme.borderSubtle.opacity(0.7))
            .frame(width: 1, height: 16)
            .accessibilityHidden(true)
    }
}

private struct DiffActionButton: View {
    let summary: ThreadComposerBannerCard.DiffSummary
    let expandsSpacer: Bool
    let fixedTextWidth: Bool
    @State private var isHovered = false

    private var fileText: String {
        summary.fileCount == 1 ? "1 file changed" : "\(summary.fileCount) files changed"
    }

    var body: some View {
        Button(action: summary.onOpen) {
            HStack(spacing: 8) {
                Image(systemName: "plusminus.circle")
                    .font(.system(size: ClaudeTheme.size(16), weight: .semibold))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .accessibilityHidden(true)

                Text(fileText)
                    .font(.system(size: ClaudeTheme.size(13), weight: .medium))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                    .lineLimit(1)
                    .fixedSize(horizontal: fixedTextWidth, vertical: false)
                    .contentTransition(.numericText(value: Double(summary.fileCount)))
                    .animation(.easeInOut(duration: 0.25), value: summary.fileCount)

                if summary.added > 0 || summary.removed > 0 {
                    HStack(spacing: 6) {
                        if summary.added > 0 {
                            Text("+\(summary.added)")
                                .foregroundStyle(ClaudeTheme.statusSuccess)
                                .contentTransition(.numericText(value: Double(summary.added)))
                        }
                        if summary.removed > 0 {
                            Text("−\(summary.removed)")
                                .foregroundStyle(ClaudeTheme.statusError)
                                .contentTransition(.numericText(value: Double(summary.removed)))
                        }
                    }
                    .font(.system(size: ClaudeTheme.size(11), weight: .semibold, design: .monospaced))
                    .fixedSize()
                    .animation(.easeInOut(duration: 0.25), value: summary.added)
                    .animation(.easeInOut(duration: 0.25), value: summary.removed)
                }

                if expandsSpacer {
                    Spacer(minLength: 8)
                }

                Text("View Diff")
                    .font(.system(size: ClaudeTheme.size(12), weight: .semibold))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(
                        ClaudeTheme.surfaceSecondary.opacity(isHovered ? 1 : 0.85),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(ClaudeTheme.borderSubtle.opacity(isHovered ? 0.9 : 0), lineWidth: 1)
                    )
                    .fixedSize()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("thread-diff-banner")
        .onHover { isHovered = $0 }
        .pointerCursorOnHover()
        .animation(.easeInOut(duration: 0.12), value: isHovered)
        .help(String(localized: "Open this thread's changes"))
    }
}

private struct CleanupReviewActionButton: View {
    let summary: ThreadComposerBannerCard.CleanupSummary
    let includeSize: Bool
    let expandsSpacer: Bool
    let fixedTextWidth: Bool
    @State private var isHovered = false

    private var countText: String {
        summary.itemCount == 1 ? "1 temporary item" : "\(summary.itemCount) temporary items"
    }

    var body: some View {
        Button(action: summary.onReview) {
            HStack(spacing: 8) {
                Image(systemName: "trash")
                    .font(.system(size: ClaudeTheme.size(14), weight: .medium))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .accessibilityHidden(true)

                HStack(spacing: 4) {
                    Text(countText)
                        .font(.system(size: ClaudeTheme.size(13), weight: .medium))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                        .lineLimit(1)
                        .fixedSize(horizontal: fixedTextWidth, vertical: false)

                    if includeSize, let size = summary.formattedTotalSize {
                        Text("·")
                            .foregroundStyle(ClaudeTheme.textSecondary)
                            .accessibilityHidden(true)
                        Text(size)
                            .font(.system(size: ClaudeTheme.size(12), weight: .medium))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                            .monospacedDigit()
                            .lineLimit(1)
                            .fixedSize()
                    }
                }

                if expandsSpacer {
                    Spacer(minLength: 8)
                }

                Text("Review Files…")
                    .font(.system(size: ClaudeTheme.size(12), weight: .semibold))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(
                        ClaudeTheme.surfaceSecondary.opacity(isHovered ? 1 : 0.85),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(ClaudeTheme.borderSubtle.opacity(isHovered ? 0.9 : 0), lineWidth: 1)
                    )
                    .fixedSize()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("thread-cleanup-review")
        .onHover { isHovered = $0 }
        .pointerCursorOnHover()
        .animation(.easeInOut(duration: 0.12), value: isHovered)
        .help(String(localized: "Review temporary files for this thread"))
    }
}

private struct CleanupDismissActionButton: View {
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text("Not now")
                .font(.system(size: ClaudeTheme.size(12), weight: .medium))
                .foregroundStyle(isHovered ? ClaudeTheme.textPrimary : ClaudeTheme.textSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    isHovered ? ClaudeTheme.surfaceSecondary.opacity(0.85) : Color.clear,
                    in: Capsule()
                )
                .fixedSize()
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("thread-cleanup-dismiss")
        .onHover { isHovered = $0 }
        .pointerCursorOnHover()
        .animation(.easeInOut(duration: 0.12), value: isHovered)
        .help(String(localized: "Hide until this thread's temporary files change"))
    }
}

#if DEBUG
#Preview("Shared Card — Wide") {
    VStack(spacing: 8) {
        ThreadComposerBannerCard(
            diff: .init(fileCount: 3, added: 42, removed: 11, onOpen: {}),
            cleanup: .init(itemCount: 2, totalBytes: 14_800_000, onReview: {}, onDismiss: {})
        )
        ThreadComposerBannerCard(
            diff: nil,
            cleanup: .init(itemCount: 2, totalBytes: 14_800_000, onReview: {}, onDismiss: {})
        )
    }
    .padding(.vertical, 16)
    .frame(width: 780)
    .background(ClaudeTheme.background)
}

#Preview("Narrow Width With Permission Prompt") {
    VStack(spacing: 8) {
        PendingActionBanner(
            icon: "exclamationmark.shield.fill",
            title: "1 permission request pending",
            actionTitle: "Review",
            action: {}
        )
        ThreadComposerBannerCard(
            diff: .init(fileCount: 3, added: 42, removed: 11, onOpen: {}),
            cleanup: .init(itemCount: 2, totalBytes: 14_800_000, onReview: {}, onDismiss: {})
        )
    }
    .padding(.vertical, 16)
    .frame(width: 460)
    .background(ClaudeTheme.background)
}
#endif
