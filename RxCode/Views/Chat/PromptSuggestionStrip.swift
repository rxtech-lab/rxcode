import SwiftUI
import RxCodeCore
import RxCodeChatKit

enum PromptSuggestionSettings {
    static let enabledKey = "promptSuggestionsEnabled"

    /// Apple Intelligence's warm gradient, used for suggestion text.
    static let gradient = LinearGradient(
        colors: [
            Color(red: 1.00, green: 0.62, blue: 0.24),
            Color(red: 1.00, green: 0.48, blue: 0.28),
            Color(red: 1.00, green: 0.32, blue: 0.45),
        ],
        startPoint: .leading,
        endPoint: .trailing
    )
}

/// New threads show conversation starters below the composer. After a turn,
/// follow-ups appear above it. Clicking a suggestion puts it in the composer.
struct PromptSuggestionStrip: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    @Environment(RepositoryStatus.self) private var repository
    @Environment(ChatBridge.self) private var chatBridge
    @AppStorage(PromptSuggestionSettings.enabledKey) private var isEnabled = true
    @State private var starterHeight: CGFloat = 0

    private enum Request: Equatable {
        case starters(key: String, context: PromptSuggestionService.ProjectContext)
        case followUps(key: String, context: PromptSuggestionService.ThreadContext)

        var key: String {
            switch self {
            case .starters(let key, _), .followUps(let key, _): key
            }
        }

        static func == (lhs: Request, rhs: Request) -> Bool { lhs.key == rhs.key }
    }

    var body: some View {
        let idle = isComposerIdle
        let request = idle ? currentRequest : nil
        let hidingStarters = windowState.currentSessionId == nil && !idle
        let store = appState.promptSuggestions
        // Keep the task mounted even before there is a loading row or a result.
        VStack(alignment: .leading, spacing: 0) {
            if let request, !store.isDismissed(request.key) {
                if let prompts = store.suggestions[request.key], !prompts.isEmpty {
                    suggestionList(prompts, key: request.key)
                } else if store.loadingKeys.contains(request.key) {
                    loadingRow
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // The new-thread stack is centered. Keep its footprint while the draft is edited.
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            if !hidingStarters { starterHeight = height }
        }
        .frame(height: hidingStarters ? starterHeight : nil, alignment: .top)
        .opacity(hidingStarters ? 0 : 1)
        .allowsHitTesting(idle)
        .accessibilityHidden(!idle)
        .animation(.easeOut(duration: 0.18), value: hidingStarters)
        .animation(.smooth(duration: 0.25), value: request?.key)
        .animation(.smooth(duration: 0.25), value: request.flatMap { store.suggestions[$0.key] })
        .task(id: request?.key) {
            guard let request else { return }
            // Let the transcript settle (and quick thread switches pass)
            // before spending a model call.
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            switch request {
            case .starters(let key, let context):
                await store.loadStarters(key: key, context: context)
            case .followUps(let key, let context):
                await store.loadFollowUps(key: key, context: context)
            }
        }
    }

    // MARK: - Views

    private func suggestionList(_ prompts: [String], key: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if windowState.currentSessionId != nil {
                HStack(spacing: 6) {
                    Image(systemName: "apple.intelligence")
                        .font(.system(size: ClaudeTheme.size(11), weight: .semibold))
                        .foregroundStyle(PromptSuggestionSettings.gradient)
                    Text("Suggested follow-ups")
                        .font(.system(size: ClaudeTheme.size(11), weight: .medium))
                        .foregroundStyle(ClaudeTheme.textTertiary)
                    Spacer(minLength: 8)
                    Button {
                        withAnimation(.smooth(duration: 0.2)) {
                            appState.promptSuggestions.dismiss(key)
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: ClaudeTheme.size(9), weight: .semibold))
                            .foregroundStyle(ClaudeTheme.textTertiary)
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Hide suggestions")
                    .accessibilityLabel("Hide suggestions")
                }
                .padding(.horizontal, 4)
            }

            ForEach(prompts, id: \.self) { prompt in
                PromptSuggestionChip(prompt: prompt) { apply(prompt) }
                    .contextMenu {
                        Button("Hide suggestions") { appState.promptSuggestions.dismiss(key) }
                    }
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("prompt-suggestions")
    }

    private var loadingRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "apple.intelligence")
                .symbolEffect(.pulse, options: .repeating)
            Text("Thinking of suggestions…")
        }
        .font(.system(size: ClaudeTheme.size(11), weight: .medium))
        .foregroundStyle(PromptSuggestionSettings.gradient)
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
        .transition(.opacity)
    }

    // MARK: - Actions

    private func apply(_ prompt: String) {
        guard isComposerIdle else { return }
        windowState.inputText = prompt
        windowState.requestInputFocus = true
    }

    // MARK: - Context

    /// Suggestions only make sense while the user has nothing typed and the
    /// agent is not busy or waiting on an approval.
    private var isComposerIdle: Bool {
        windowState.inputText.isEmpty
            && windowState.attachments.isEmpty
            && windowState.messageQueue.isEmpty
            && !windowState.pendingPermissions.contains { $0.isShown(inSession: windowState.currentSessionId) }
    }

    private var currentRequest: Request? {
        guard isEnabled,
              PromptSuggestionService.isAvailable,
              let project = windowState.selectedProject,
              chatBridge.studioKind == .chat,
              !chatBridge.isStreaming,
              !chatBridge.isLoadingFromDisk
        else { return nil }

        guard let sessionId = windowState.currentSessionId else {
            guard chatBridge.messages.isEmpty else { return nil }
            return startersRequest(for: project)
        }
        return followUpsRequest(sessionId: sessionId)
    }

    private func startersRequest(for project: Project) -> Request {
        let recent = appState.allSessionSummaries
            .filter { $0.projectId == project.id && !$0.isArchived && !$0.isSideChat }
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(8)
        var tree: GitWorkingTree?
        if let path = appState.sourceControlPath(in: windowState), repository.path == path,
           case .ready(let current) = repository.state {
            tree = current
        }
        let titles = recent.map { String($0.title.prefix(140)) }
        let key = "starters:\(project.id):\(tree?.root ?? ""):\(tree?.headCommit ?? ""):\(titles.hashValue)"
        let context = PromptSuggestionService.ProjectContext(
            projectName: project.isGlobalChat ? "General chat" : project.name,
            recentThreadTitles: titles,
            repositoryRoot: tree?.root
        )
        return .starters(key: key, context: context)
    }

    private func followUpsRequest(sessionId: String) -> Request? {
        let messages = chatBridge.messages
        guard let last = messages.last, last.role == .assistant, !last.isStreaming, !last.isError,
              let lastUserIndex = messages.lastIndex(where: { $0.role == .user })
        else { return nil }

        let response = messages[messages.index(after: lastUserIndex)...]
            .filter { $0.role == .assistant }
            .map(\.content)
            .joined(separator: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let userText = messages[lastUserIndex].content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !response.isEmpty, !userText.isEmpty else { return nil }

        let title = appState.allSessionSummaries.first { $0.id == sessionId }?.title
        let context = PromptSuggestionService.ThreadContext(
            title: title,
            lastUserMessage: userText,
            lastAssistantResponse: response
        )
        return .followUps(key: "followups:\(sessionId):\(last.id.uuidString)", context: context)
    }
}

/// One suggestion, drawn as a capsule with Apple Intelligence gradient text.
private struct PromptSuggestionChip: View {
    let prompt: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(prompt)
                .font(.system(size: ClaudeTheme.size(12.5), weight: .semibold))
                .foregroundStyle(PromptSuggestionSettings.gradient)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    Capsule()
                        .fill(isHovered ? ClaudeTheme.surfaceSecondary : ClaudeTheme.inputBackground)
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            isHovered ? AnyShapeStyle(PromptSuggestionSettings.gradient.opacity(0.6)) : AnyShapeStyle(ClaudeTheme.inputBorder),
                            lineWidth: 1
                        )
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .help("Use this prompt")
        .accessibilityHint("Puts this prompt in the message box")
    }
}

#Preview("Suggestion chips") {
    VStack(alignment: .leading, spacing: 6) {
        Label("Suggested follow-ups", systemImage: "apple.intelligence")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
        PromptSuggestionChip(prompt: "Add unit tests for the new suggestion store") {}
        PromptSuggestionChip(prompt: "Show follow-up suggestions on the iPhone app too") {}
        PromptSuggestionChip(prompt: "Review the diff for any regressions") {}
    }
    .padding(20)
    .frame(width: 560, alignment: .leading)
    .background(ClaudeTheme.background)
}
