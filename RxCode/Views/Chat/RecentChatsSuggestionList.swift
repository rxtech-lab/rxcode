import SwiftUI
import RxCodeCore
import RxCodeChatKit

/// Shown below the input box on the new-thread page as a grid of thread cards
/// so the user can quickly resume recent or pinned work.
struct RecentChatsSuggestionList: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    @Environment(ChatBridge.self) private var chatBridge

    @State private var renamingSession: ChatSession?
    @State private var renameText = ""
    @State private var sessionToDelete: ChatSession?
    @State private var sessionToArchive: ChatSession?

    var body: some View {
        if shouldShow {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Jump back in")
                        .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 8)
                    Text("^[\(scopedCount) thread](inflect: true)")
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(ClaudeTheme.textTertiary)
                        .monospacedDigit()
                }
                .padding(.horizontal, 4)

                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 210), spacing: 10, alignment: .top)],
                    alignment: .leading,
                    spacing: 10
                ) {
                    ForEach(suggestions, id: \.id) { summary in
                        suggestionCard(summary)
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 18)
            .padding(.bottom, 8)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("recent-threads-list")
            .alert("Delete Session", isPresented: isDeletingSessionBinding) {
                Button("Delete", role: .destructive) {
                    if let session = sessionToDelete {
                        Task { await appState.deleteSession(session, in: windowState) }
                    }
                    sessionToDelete = nil
                }
                Button("Cancel", role: .cancel) {
                    sessionToDelete = nil
                }
            } message: {
                if sessionToDelete?.benchmarkID != nil {
                    Text("All agent histories in this benchmark will be deleted. This action cannot be undone.")
                } else if let session = sessionToDelete {
                    Text("\"\(session.title)\" will be deleted. This action cannot be undone.")
                } else {
                    Text("This session will be deleted. This action cannot be undone.")
                }
            }
            .alert("Archive Chat", isPresented: isArchivingSessionBinding) {
                Button("Archive", role: .destructive) {
                    if let session = sessionToArchive {
                        Task { await appState.archiveSession(session, in: windowState) }
                    }
                    sessionToArchive = nil
                }
                Button("Cancel", role: .cancel) {
                    sessionToArchive = nil
                }
            } message: {
                if let session = sessionToArchive {
                    Text("\"\(session.title)\" will be archived. Archived chats are hidden from the active list and can be restored from Archived.")
                } else {
                    Text("This chat will be archived. Archived chats are hidden from the active list and can be restored from Archived.")
                }
            }
            .alert("Rename Session", isPresented: isRenamingBinding) {
                TextField("Session name", text: $renameText)
                Button("Rename") {
                    if let session = renamingSession, !renameText.isEmpty {
                        Task { await appState.renameSession(session, to: renameText) }
                    }
                    renamingSession = nil
                }
                Button("Cancel", role: .cancel) {
                    renamingSession = nil
                }
            }
        }
    }

    private func suggestionCard(_ summary: ChatSession.Summary) -> some View {
        let isRemote = appState.usesRemoteRuntime(summary)
        return Button {
            appState.selectSession(id: summary.id, in: windowState)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    if summary.isPinned || !isRemote {
                        Image(systemName: summary.isPinned ? "pin.fill" : "text.bubble")
                            .font(.system(size: ClaudeTheme.size(10), weight: .semibold))
                            .foregroundStyle(summary.isPinned ? ClaudeTheme.accent : ClaudeTheme.textTertiary)
                            .help(summary.isPinned ? String(localized: "Pinned") : "")
                    }
                    if isRemote { RemoteRuntimeIcon() }

                    if let branch = summary.worktreeBranch, !branch.isEmpty {
                        Label(branch, systemImage: "arrow.triangle.branch")
                            .labelStyle(.titleAndIcon)
                            .font(.system(size: ClaudeTheme.size(10), weight: .medium))
                            .foregroundStyle(ClaudeTheme.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: 6)

                    Text(summary.updatedAt, format: .relative(presentation: .named, unitsStyle: .abbreviated))
                        .font(.system(size: ClaudeTheme.size(10.5)))
                        .foregroundStyle(ClaudeTheme.textTertiary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize()
                }

                Text(summary.title)
                    .font(.system(size: ClaudeTheme.size(12.5), weight: .medium))
                    .foregroundStyle(ClaudeTheme.textPrimary.opacity(0.9))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Spacer(minLength: 0)
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 82, maxHeight: 82, alignment: .topLeading)
            .contentShape(RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusMedium))
        }
        .buttonStyle(.plain)
        .threadCardStyle()
        .accessibilityLabel(summary.title)
        .accessibilityValue(isRemote ? Text("Remote Runtime") : Text(""))
        .threadContextMenu(for: summary.id) {
            let chatSession = summary.makeSession()

            Button {
                renameText = summary.title
                renamingSession = chatSession
            } label: {
                Label("Rename", systemImage: "pencil")
            }

            Button {
                Task { await appState.togglePinSession(chatSession) }
            } label: {
                if summary.isPinned {
                    Label("Unpin", systemImage: "pin.slash")
                } else {
                    Label("Pin", systemImage: "pin")
                }
            }

            Button {
                if summary.isArchived {
                    Task {
                        await appState.unarchiveSession(chatSession, in: windowState)
                    }
                } else {
                    sessionToArchive = chatSession
                }
            } label: {
                if summary.isArchived {
                    Label("Unarchive", systemImage: "tray.and.arrow.up")
                } else {
                    Label("Archive", systemImage: "archivebox")
                }
            }

            let hookItems = appState.threadContextMenuItems(for: summary)
            if !hookItems.isEmpty {
                Divider()
                HookContextMenuItems(items: hookItems)
            }

            Divider()

            Button(role: .destructive) {
                sessionToDelete = chatSession
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    private var shouldShow: Bool {
        guard windowState.selectedProject != nil else { return false }
        guard windowState.currentSessionId == nil else { return false }
        // Mirror ChatView.isEmptyState: avoid showing the suggestion list under
        // an active conversation when messages briefly outlive the session id
        // (e.g. just after a streaming session ends and currentSessionId resets).
        guard chatBridge.messages.isEmpty, !chatBridge.isStreaming else { return false }
        return !suggestions.isEmpty
    }

    private var scopedSummaries: [ChatSession.Summary] {
        guard let projectId = windowState.selectedProject?.id else { return [] }
        return appState.allSessionSummaries
            .filter { $0.projectId == projectId && !$0.isArchived && !$0.isSideChat }
            .groupingBenchmarks()
    }

    private var scopedCount: Int { scopedSummaries.count }

    private var suggestions: [ChatSession.Summary] {
        let scoped = scopedSummaries
        let pinned = scoped
            .filter { $0.isPinned }
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(3)
        // Pinned threads take at most half of the six cards so recent work
        // always stays visible.
        let unpinnedLimit = 6 - pinned.count
        let unpinned = scoped
            .filter { !$0.isPinned }
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(unpinnedLimit)
        return Array(pinned) + Array(unpinned)
    }

    private var isDeletingSessionBinding: Binding<Bool> {
        Binding(
            get: { sessionToDelete != nil },
            set: { if !$0 { sessionToDelete = nil } }
        )
    }

    private var isArchivingSessionBinding: Binding<Bool> {
        Binding(
            get: { sessionToArchive != nil },
            set: { if !$0 { sessionToArchive = nil } }
        )
    }

    private var isRenamingBinding: Binding<Bool> {
        Binding(
            get: { renamingSession != nil },
            set: { if !$0 { renamingSession = nil } }
        )
    }
}

// MARK: - Thread Card Style

private struct ThreadCardStyleModifier: ViewModifier {
    @State private var isHovered = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusMedium)
        content
            .background(shape.fill(ClaudeTheme.surfaceSecondary.opacity(isHovered ? 0.85 : 0.4)))
            .overlay(shape.strokeBorder(isHovered ? ClaudeTheme.accent.opacity(0.45) : ClaudeTheme.borderSubtle, lineWidth: 1))
            .scaleEffect(isHovered ? 1.01 : 1)
            .animation(.easeOut(duration: 0.15), value: isHovered)
            .onHover { isHovered = $0 }
    }
}

private extension View {
    func threadCardStyle() -> some View {
        modifier(ThreadCardStyleModifier())
    }
}
