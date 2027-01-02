import RxCodeCore
import SwiftUI

struct GitCommitSheet: View {
    let tree: GitWorkingTree
    @Binding var message: String
    var amend: GitAmendDraft? = nil
    var repairStore: GitWorkflowStore? = nil
    var inspectorProject: Project? = nil
    @Environment(AppState.self) private var appState
    @Environment(RepositoryStatus.self) private var repository
    @Environment(\.dismiss) private var dismiss
    @State private var operation: LocalizedStringResource?
    @State private var error: String?
    @State private var commitFailure: GitOperationFailure?
    private enum HookEditor: Identifiable {
        case global, project
        var id: Self { self }
    }
    @State private var editingHooks: HookEditor?
    @State private var hookRun: GitCommitHookRun?
    @State private var checkTask: Task<Void, Never>?
    @FocusState private var editingMessage: Bool

    private var project: Project? {
        inspectorProject ?? repairStore?.repairProject(in: appState) ?? appState.projects.first { $0.path == tree.root }
    }

    private var commitHooks: [HookProfile] {
        guard let project else { return [] }
        return appState.enabledHookProfiles(projectId: project.id, trigger: .beforeCommit)
    }

    private var canCommit: Bool {
        if let project, !appState.hooksReadyForExecution(projectId: project.id) { return false }
        if let amend, message == amend.message { return true }
        return (amend != nil || !tree.changes.staged.isEmpty)
            && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var checkoutLabel: String {
        guard let amend else { return tree.head }
        let commit = amend.commit.shortID
        return amend.branch.map { "\($0) · \(commit)" } ?? commit
    }

    var body: some View {
        if let repairStore, let commitFailure {
            GitOperationFailureView(store: repairStore, failure: commitFailure) { self.commitFailure = nil }
        } else {
            form
        }
    }

    private var form: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label(checkoutLabel, systemImage: "arrow.triangle.branch")
                        .font(.subheadline.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    if project != nil {
                        Button("Before Commit (\(commitHooks.count))", systemImage: "checklist") { editingHooks = .project }
                            .controlSize(.small)
                            .help("Edit project checks for commits and amends")
                            .accessibilityIdentifier("git-commit-hooks")
                        Button("Global Hooks", systemImage: "globe") { editingHooks = .global }
                            .labelStyle(.iconOnly)
                            .controlSize(.small)
                            .help("Edit global checks for commits and amends")
                            .accessibilityIdentifier("git-global-commit-hooks")
                    }
                }
                messageHeader
                TextEditor(text: $message)
                    .font(.body.monospaced())
                    .focused($editingMessage)
                    .padding(4)
                    .frame(minHeight: 90, maxHeight: 150)
                    .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(ClaudeTheme.borderSubtle) }
                    .accessibilityLabel("Commit message")
                GitCommitFilesView(tree: tree, amend: amend).equatable()
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .navigationTitle(amend == nil ? "Commit changes" : "Amend Commit")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(amend == nil ? "Commit" : "Amend") { commit() }
                        .disabled(!canCommit)
                        .accessibilityIdentifier("git-commit-submit")
                }
            }
        }
        .frame(minWidth: 420, idealWidth: 520, maxWidth: .infinity, minHeight: 420, idealHeight: 560, maxHeight: .infinity)
        .disabled(operation != nil || hookRun != nil)
        .interactiveDismissDisabled(operation != nil || hookRun != nil)
        .overlay {
            if let hookRun {
                GitCommitHookProgress(run: hookRun) {
                    if hookRun.failure != nil { self.hookRun = nil }
                    else { checkTask?.cancel() }
                }
            } else {
                GitOperationOverlay(operation: operation)
            }
        }
        .task(id: project?.id) {
            if let project { await appState.loadHooksForExecution(projectId: project.id) }
        }
        .onDisappear { checkTask?.cancel() }
        .sheet(item: $editingHooks) { scope in
            if let project {
                NavigationStack {
                    HookConfigurationsView(project: scope == .global ? nil : project, commitOnly: true) { editingHooks = nil }
                }
                .frame(minWidth: 760, idealWidth: 820, maxWidth: .infinity,
                       minHeight: 560, idealHeight: 620, maxHeight: .infinity)
            }
        }
        .alert("Git operation failed", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
        .onAppear { editingMessage = true }
    }

    private var messageHeader: some View {
        @Bindable var appState = appState
        let sections = appState.codingModelSections
        let key = appState.commitMessageModelKey
        let model = sections.lazy.flatMap(\.models).first { $0.key == key }
        let unavailable = !key.isEmpty && model == nil
        return HStack {
            Text("Commit message").font(.headline).fixedSize()
            Spacer(minLength: 4)
            Picker("Commit message model", selection: $appState.commitMessageModelKey) {
                Text("Settings Default").tag("")
                if unavailable {
                    Text("Selected model unavailable").tag(key).disabled(true)
                }
                ForEach(sections) { section in
                    Section(section.title) {
                        ForEach(section.models, id: \.key) { model in
                            Text(verbatim: model.displayName).tag(model.key)
                        }
                    }
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .lineLimit(1)
            .frame(maxWidth: 180)
            .help("Commit message model")
            .accessibilityIdentifier("git-commit-model")
            Button("Generate", systemImage: "sparkles") { generate(with: model) }
                .fixedSize()
                .disabled(tree.changes.staged.isEmpty || unavailable)
        }
    }

    private func generate(with model: AgentModel?) {
        guard operation == nil, !tree.changes.staged.isEmpty else { return }
        operation = model.map { "Drafting with \($0.displayName)…" } ?? "Generating message…"
        Task {
            defer { operation = nil }
            async let diff = GitHelper.stagedDiff(at: tree.root)
            async let stat = GitHelper.stagedStat(at: tree.root)
            let summary = tree.changes.staged.map { "\($0.statusChar) \($0.displayPath)" }.joined(separator: "\n")
            do {
                if let result = try await appState.generateCommitMessage(
                    diff: diff, stat: stat, fileSummary: summary, model: model, cwd: tree.root
                ) {
                    message = result
                } else if let model {
                    error = String(localized: "\(model.displayName) couldn't generate a commit message. Try again or choose another model.")
                } else {
                    error = String(localized: "Configure a summarization provider in Settings to generate a commit message.")
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func commit() {
        guard operation == nil, hookRun == nil, canCommit, let path = repository.path else { return }
        let draft = message
        let run = GitCommitHookRun(hooks: commitHooks)
        if let project, !run.hooks.isEmpty {
            hookRun = run
            checkTask = Task {
                let passed = await run.run(in: appState, project: project, tree: tree, amend: amend, message: draft)
                checkTask = nil
                guard passed, !Task.isCancelled, repository.path == path else {
                    if run.failure == nil { hookRun = nil }
                    if repository.path == path { await repository.refresh(at: path) }
                    return
                }
                hookRun = nil
                performCommit(draft, path: path)
            }
        } else {
            performCommit(draft, path: path)
        }
    }

    private func performCommit(_ draft: String, path: String) {
        operation = amend == nil ? "Committing…" : "Amending commit…"
        Task {
            let failure = await GitOperationFailure.run(amend == nil ? "Commit" : "Amend Commit") {
                if let amend {
                    await GitWorkflow.amend(
                        message: draft == amend.message ? nil : draft, replacing: amend.commit.id, on: amend.branch, at: tree.root
                    )
                } else {
                    await GitHelper.commit(message: draft, at: tree.root)
                }
            }
            operation = "Updating file lists…"
            await repository.refresh(at: path)
            operation = nil
            if let failure {
                if repairStore != nil {
                    commitFailure = failure
                } else {
                    error = failure.output
                }
            } else {
                message = ""
                dismiss()
            }
        }
    }
}

/// Keep the file list independent of the commit editor's keystrokes and progress updates.
private struct GitCommitFilesView: View, Equatable {
    let tree: GitWorkingTree
    let amend: GitAmendDraft?
    @State private var selectedPath: String?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.tree.root == rhs.tree.root, lhs.amend?.changes.id == rhs.amend?.changes.id else { return false }
        let previous = lhs.tree.changes.trees?.staged.id
        let current = rhs.tree.changes.trees?.staged.id
        return previous == current && (previous != nil || lhs.tree.changes.staged == rhs.tree.changes.staged)
    }

    var body: some View {
        if tree.changes.staged.isEmpty && (amend?.files.isEmpty ?? true) {
            ContentUnavailableView(amend == nil ? "No staged files" : "No file changes", systemImage: "tray")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(selection: $selectedPath) {
                if !tree.changes.staged.isEmpty {
                    Section("Staged files (\(tree.changes.staged.count))") {
                        if let changes = tree.changes.trees?.staged {
                            GitChangedFileTree(changes: changes, isSelected: { $0 == selectedPath }) { file in
                                GitWorkingFileRow(file: file)
                            }
                        } else {
                            ForEach(tree.changes.staged) { file in
                                ChangeFileRow(file: file)
                                    .tag("s:" + file.displayPath)
                            }
                        }
                    }
                }
                if let amend, !amend.files.isEmpty {
                    Section("In original commit (\(amend.files.count))") {
                        GitChangedFileTree(changes: amend.changes, isSelected: { $0 == selectedPath }) { file in
                            GitCommitFileRow(file: file)
                        }
                    }
                }
            }
            .listStyle(.inset)
            .contextMenu(forSelectionType: String.self) { selectedTags in
                let relativePaths = selectedTags.compactMap(Self.relativePath(from:))
                if !relativePaths.isEmpty {
                    GitFileSystemContextMenuItems(
                        paths: GitFileSystemActions.absolutePaths(for: relativePaths, root: tree.root)
                    )
                }
            }
        }
    }

    private nonisolated static func relativePath(from tag: String) -> String? {
        for prefix in ["s:", "c:"] where tag.hasPrefix(prefix) {
            return String(tag.dropFirst(prefix.count))
        }
        return nil
    }
}

/// The commit editor stays mounted behind this overlay so a failed check
/// can return to the same draft and selection.
private struct GitCommitHookProgress: View {
    let run: GitCommitHookRun
    let action: () -> Void
    @State private var contentHeight: CGFloat = 160

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(run.failure == nil ? "Before Commit" : "Commit blocked")
                    .font(.title3.weight(.semibold))
                Spacer()
                Text("Check \(run.index + 1) of \(run.hooks.count)")
                    .monospacedDigit()
                    .foregroundStyle(ClaudeTheme.textSecondary)
            }
            ScrollView {
                checks.onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { contentHeight = $0 }
            }
            .frame(height: min(contentHeight, 240))
            .scrollBounceBehavior(.basedOnSize)
            HStack {
                Spacer()
                Button(run.failure == nil ? "Stop Checks" : "Back to Commit", action: action)
                    .accessibilityIdentifier("git-commit-hook-action")
            }
        }
        .padding(20)
        .background(ClaudeTheme.surfacePrimary, in: .rect(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(ClaudeTheme.borderSubtle) }
        .shadow(color: .black.opacity(0.12), radius: 16, y: 5)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial)
    }

    private var checks: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(run.hooks.enumerated()), id: \.element.id) { index, hook in
                HStack(spacing: 10) {
                    icon(at: index).frame(width: 18, height: 18)
                    Text(verbatim: hook.name.isEmpty ? hook.action.displayName : hook.name)
                        .fontWeight(index == run.index ? .semibold : .regular)
                    if hook.projectId == HookProfile.globalScopeID {
                        Text("Global").font(.caption).foregroundStyle(ClaudeTheme.textSecondary)
                    }
                    Spacer()
                    if index == run.index, run.failure == nil {
                        Text(run.started, style: .timer).monospacedDigit().foregroundStyle(ClaudeTheme.textSecondary)
                    }
                }
                .opacity(index > run.index ? 0.6 : 1)
                .accessibilityElement(children: .combine)
            }
            if let failure = run.failure {
                Divider()
                if run.hooks[run.index].action == .agentChat {
                    BriefingMarkdownView(text: failure)
                } else {
                    Text(verbatim: failure).font(.callout.monospaced())
                }
            } else if !run.detail.isEmpty {
                Divider()
                Text(verbatim: run.detail).font(.callout.monospaced()).foregroundStyle(ClaudeTheme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    @ViewBuilder private func icon(at index: Int) -> some View {
        if index < run.index {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(ClaudeTheme.statusSuccess).accessibilityLabel("Passed")
        } else if index > run.index {
            Image(systemName: "circle").foregroundStyle(ClaudeTheme.textSecondary).accessibilityLabel("Pending")
        } else if run.failure != nil {
            Image(systemName: "xmark.circle.fill").foregroundStyle(ClaudeTheme.statusError).accessibilityLabel("Failed")
        } else {
            Image(systemName: "arrow.triangle.2.circlepath")
                .foregroundStyle(ClaudeTheme.accentText)
                .symbolEffect(.rotate, isActive: true)
                .accessibilityLabel("Running")
        }
    }
}
