import RxCodeCore
import SwiftUI

/// Edits one scope's hooks in a draft until Apply is pressed.
struct HookConfigurationsView: View {
    @Environment(AppState.self) private var appState

    let project: Project?
    private var scopeID: UUID { project?.id ?? HookProfile.globalScopeID }
    var commitOnly = false
    let closeSheet: () -> Void

    @State private var draft: [HookProfile] = []
    @State private var selectedId: UUID?
    @State private var loading = true

    private var selectedIndex: Int? {
        guard let id = selectedId else { return nil }
        return draft.firstIndex { $0.id == id }
    }

    var body: some View {
        Group {
            if loading {
                ProgressView()
                    .task {
                        await appState.ensureHookProfilesLoaded(for: scopeID)
                        guard !Task.isCancelled else { return }
                        draft = appState.hookProfiles(for: scopeID).filter { !commitOnly || $0.trigger == .beforeCommit }
                        selectedId = draft.first?.id
                        loading = false
                    }
            } else if draft.isEmpty {
                ContentUnavailableView {
                    Label(commitOnly ? "No Before Commit Hooks" : "No hooks yet", systemImage: "bolt.horizontal.circle")
                } description: {
                    if project == nil {
                        Text("Global hooks apply to every project in this workspace, including projects you add later.")
                    } else if commitOnly {
                        Text("Run checks in order when you commit or amend in Flowcy’s Git dialog. A failed check stops the commit.")
                    }
                } actions: {
                    addMenu
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if commitOnly {
                HStack(spacing: 0) {
                    hookList.frame(width: 250)
                    Divider()
                    detailPane.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                // The native split view extends behind the sheet's title on macOS 27.
                // Inset its panes so the divider still reaches the title bar.
                HSplitView {
                    hookList
                        .padding(.top, 48)
                        .frame(minWidth: 220, idealWidth: 240, maxWidth: 280, maxHeight: .infinity)
                    detailPane
                        .padding(.top, 48)
                        .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(project?.name ?? String(localized: "Global Hooks"))
        .navigationSubtitle(subtitle)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", action: closeSheet)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Apply") { applyAndDismiss() }
                    .disabled(loading)
            }
        }
    }

    private var subtitle: String {
        if project == nil {
            return commitOnly ? String(localized: "Before Commit · All projects") : String(localized: "All projects in this workspace")
        }
        return commitOnly ? String(localized: "Before Commit") : String(localized: "Project Hooks")
    }

    // MARK: - Sections

    private var hookList: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("^[\(draft.count) hook](inflect: true)")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                if commitOnly {
                    Button("Move Up", systemImage: "chevron.up") { moveSelected(by: -1) }
                        .disabled((selectedIndex ?? 0) == 0)
                        .help("Run earlier")
                    Button("Move Down", systemImage: "chevron.down") { moveSelected(by: 1) }
                        .disabled((selectedIndex ?? draft.count) >= draft.count - 1)
                        .help("Run later")
                }
                addMenu
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Add Hook")
                Button("Duplicate Hook", systemImage: "doc.on.doc") { duplicateSelected() }
                    .disabled(selectedId == nil)
                    .help("Duplicate Hook")
                Button("Delete Hook", systemImage: "trash") { deleteSelected() }
                    .disabled(selectedId == nil)
                    .help("Delete Hook")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            ClaudeThemeDivider()

            List(selection: $selectedId) {
                ForEach(HookTrigger.allCases, id: \.self) { trigger in
                    let hooks = draft.filter { $0.trigger == trigger }
                    if !hooks.isEmpty {
                        Section(trigger.displayName) {
                            ForEach(hooks) { hook in
                                hookRow(hook)
                                    .themedListRow(hook.id, selection: selectedId)
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .padding(.horizontal, 8)
        }
        .background(ClaudeTheme.sidebarBackground)
    }

    @ViewBuilder
    private var detailPane: some View {
        if let idx = selectedIndex {
            HookProfileDetailForm(hook: $draft[idx], project: project, commitOnly: commitOnly)
                .id(draft[idx].id)
        } else {
            ContentUnavailableView("Select or add a hook to edit", systemImage: "bolt.horizontal.circle")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func hookRow(_ hook: HookProfile) -> some View {
        HStack {
            Image(systemName: iconName(for: hook))
                .frame(width: 18)
            Text(hook.name.isEmpty ? "Untitled" : hook.name)
                .lineLimit(1)
            if !hook.enabled {
                Spacer()
                Text("Disabled")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// SF Symbol per hook — built-in actions get their own glyph; command hooks
    /// fall back to the per-type icon (matches `RunConfigurationsView`).
    private func iconName(for hook: HookProfile) -> String {
        switch hook.action {
        case .lint: return "checklist"
        case .agentChat: return "bubble.left.and.text.bubble.right"
        case .codeReview: return "checkmark.seal.fill"
        case .commitPush: return "arrow.up.circle.fill"
        case .sendMessage: return "paperplane.fill"
        case .clearThreadTemporaryFiles: return "trash"
        case .command:
            switch hook.type {
            case .xcode: return "hammer.fill"
            case .make: return "wrench.and.screwdriver.fill"
            case .bash: return "terminal"
            case .packageScript: return "shippingbox.fill"
            }
        }
    }

    private var addMenu: some View {
        Menu {
            if commitOnly {
                commitActions
            } else {
                Menu("Before Commit") { commitActions }
                sessionActions
            }
        } label: {
            Label("Add Hook", systemImage: "plus")
        }
    }

    @ViewBuilder private var commitActions: some View {
        Button("Bash", systemImage: "terminal") { addHook(action: .command, trigger: .beforeCommit) }
        Button("Flowcy Lint", systemImage: "checklist") { addHook(action: .lint, trigger: .beforeCommit) }
        Button("Agent Chat", systemImage: "bubble.left.and.text.bubble.right") { addHook(action: .agentChat, trigger: .beforeCommit) }
    }

    @ViewBuilder private var sessionActions: some View {
        Group {
            Menu("Command") {
                ForEach(HookTrigger.allCases.filter { $0 != .beforeCommit }, id: \.self) { trigger in
                    Button {
                        addHook(action: .command, trigger: trigger)
                    } label: {
                        Label(trigger.displayName, systemImage: "bolt.horizontal.circle")
                    }
                }
            }
            Button {
                addHook(action: .codeReview, trigger: HookAction.codeReview.fixedTrigger ?? .beforeSessionStop)
            } label: {
                Label("Code Review", systemImage: "checkmark.seal.fill")
            }
            Button {
                addHook(action: .commitPush, trigger: HookAction.commitPush.fixedTrigger ?? .afterSessionStop)
            } label: {
                Label("Commit & Push", systemImage: "arrow.up.circle.fill")
            }
            Button {
                addHook(action: .sendMessage, trigger: HookAction.sendMessage.fixedTrigger ?? .afterSessionStop)
            } label: {
                Label("Send Message", systemImage: "paperplane.fill")
            }
            Button {
                addHook(action: .clearThreadTemporaryFiles, trigger: .afterSessionStop)
            } label: {
                Label(HookAction.clearThreadTemporaryFiles.displayName, systemImage: "trash")
            }
        }
    }

    // MARK: - Actions

    private func addHook(action: HookAction, trigger: HookTrigger) {
        let new = HookProfile(
            projectId: scopeID,
            name: action == .command ? (trigger == .beforeCommit ? "Bash" : "New Hook") : action.displayName,
            trigger: action.fixedTrigger ?? trigger,
            action: action,
            codeReview: action == .codeReview ? CodeReviewConfig() : nil,
            sendMessage: action == .sendMessage ? SendMessageConfig() : nil,
            agentChat: action == .agentChat ? AgentChatHookConfig() : nil
        )
        draft.append(new)
        selectedId = new.id
    }

    private func moveSelected(by delta: Int) {
        guard let index = selectedIndex, draft.indices.contains(index + delta) else { return }
        draft.swapAt(index, index + delta)
    }

    private func deleteSelected() {
        guard let idx = selectedIndex else { return }
        let removed = draft.remove(at: idx)
        if selectedId == removed.id {
            selectedId = draft.indices.contains(idx) ? draft[idx].id : draft.last?.id
        }
    }

    private func duplicateSelected() {
        guard let idx = selectedIndex else { return }
        var copy = draft[idx]
        copy.id = UUID()
        copy.name += " (copy)"
        copy.createdAt = Date()
        copy.updatedAt = Date()
        draft.insert(copy, at: idx + 1)
        selectedId = copy.id
    }

    private func applyAndDismiss() {
        let now = Date()
        let stamped = draft.map { hook -> HookProfile in
            var h = hook
            h.updatedAt = now
            return h
        }
        let preserved = commitOnly ? appState.hookProfiles(for: scopeID).filter { $0.trigger != .beforeCommit } : []
        appState.setHookProfiles(preserved + stamped, for: scopeID)
        closeSheet()
    }
}
