import SwiftUI
import RxCodeCore

struct ProjectLintSettings: View {
    let projectName: String
    @State var workspace: LintWorkspace
    @Environment(\.dismiss) private var dismiss
    @State private var editingSource = false
    @State private var discardAction: (() -> Void)?

    var body: some View {
        @Bindable var model = workspace
        NavigationStack {
            VStack(spacing: 0) {
                if let policy = workspace.policy {
                    HStack(spacing: 0) {
                        sidebar(policy)
                        Divider()
                        LintRuleEditor(workspace: workspace, editSource: { editingSource = true })
                            .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
                        Divider()
                        LintResultsInspector(workspace: workspace)
                            .frame(minWidth: 310, idealWidth: 344, maxWidth: 460, maxHeight: .infinity)
                    }
                    .disabled(workspace.status != nil)
                    Divider()
                    footer
                } else if let issue = workspace.installationIssue {
                    ContentUnavailableView {
                        Label("Lint Unavailable", systemImage: "wrench.and.screwdriver")
                    } description: {
                        Text(issue)
                    } actions: {
                        Button("Retry") { reload() }
                        Button("Install flowcylint…") { reload(install: true) }.buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Project Settings")
            .navigationSubtitle(projectName)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { confirm { dismiss() } }
                        .keyboardShortcut(.cancelAction)
                        .disabled(workspace.status != nil)
                }
                if workspace.policy != nil {
                    ToolbarItem {
                        Menu {
                            Toggle("Project only", isOn: Binding(get: { workspace.projectOnly }, set: { value in
                                confirm { workspace.load(scope: "project", projectOnly: value) }
                            }))
                            .disabled(workspace.scope != "project")
                            Button("Reload Settings", systemImage: "arrow.clockwise") { confirm { reload() } }
                            Button("Update flowcylint…", systemImage: "arrow.down.circle") {
                                confirm { reload(install: true) }
                            }
                        } label: {
                            Label("Lint Options", systemImage: "ellipsis.circle")
                        }.disabled(workspace.busy)
                    }
                }
            }
            .overlay {
                if let status = workspace.status {
                    LintProgress(text: status)
                }
            }
        }
        .interactiveDismissDisabled(workspace.dirty || workspace.status != nil)
        .frame(minWidth: 960, idealWidth: 1050, maxWidth: .infinity,
               minHeight: 590, idealHeight: 650, maxHeight: .infinity)
        .onAppear { if workspace.policy == nil { reload() } }
        .onDisappear { workspace.stop() }
        .sheet(isPresented: $editingSource) {
            LintSourceEditor(workspace: workspace)
        }
        .alert("Lint Failed", isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } })) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(model.failure ?? "")
        }
        .confirmationDialog("Discard unsaved lint settings?", isPresented: Binding(
            get: { discardAction != nil }, set: { if !$0 { discardAction = nil } }
        ), titleVisibility: .visible, presenting: discardAction) { action in
            Button("Discard", role: .destructive) { action() }
            Button("Cancel", role: .cancel) { }
        }
    }

    private func reload(install: Bool = false) {
        workspace.load(scope: workspace.scope, projectOnly: workspace.projectOnly, install: install)
    }

    private func confirm(_ action: @escaping () -> Void) {
        if workspace.dirty { discardAction = action }
        else { action() }
    }

    private func sidebar(_ policy: LintPolicy) -> some View {
        @Bindable var model = workspace
        return VStack(alignment: .leading, spacing: 0) {
            Label("Lint", systemImage: "checklist")
                .font(.title2.bold())
                .padding(.horizontal, 18).padding(.top, 22)
            Picker("Scope", selection: Binding(get: { workspace.scope }, set: { scope in
                confirm { workspace.load(scope: scope, projectOnly: false) }
            })) {
                Text("Global").tag("global")
                Text("Project").tag("project")
            }
            .labelsHidden().pickerStyle(.segmented)
            .padding(.horizontal, 14).padding(.vertical, 12)
            .disabled(workspace.busy)
            List(selection: $model.selectedRule) {
                ruleSection("Rules", rules: policy.catalog.filter { !$0.isLanguageServer })
                ruleSection("Language Servers", rules: policy.catalog.filter(\.isLanguageServer))
            }
            .listStyle(.sidebar)
            .environment(\.defaultMinListRowHeight, 24)
            .scrollContentBackground(.hidden)
            Divider()
            VStack(alignment: .leading, spacing: 9) {
                Text("Automation").font(.caption.bold()).foregroundStyle(.secondary)
                Toggle("Lint after successful turn", isOn: Binding(
                    get: { workspace.afterTurnSelection },
                    set: { workspace.update("afterTurn", to: .bool($0)) }
                )).toggleStyle(.checkbox)
                HStack {
                    let status = workspace.resolved?.afterTurn == true ? "Enabled" : "Disabled"
                    let scope = workspace.resolved?.sources?["afterTurn"] ?? "catalog"
                    Text("\(status) · \(scope.capitalized)")
                        .font(.caption).foregroundStyle(.secondary)
                    if workspace.draft["afterTurn"] != nil {
                        Button("Inherit") { workspace.update("afterTurn", to: nil) }
                            .buttonStyle(.link).font(.caption)
                    }
                }
            }
            .padding(16)
            .disabled(workspace.busy)
        }
        .frame(width: 225)
        .background(.quinary)
    }

    @ViewBuilder
    private func ruleSection(_ title: String, rules: [LintPolicy.Rule]) -> some View {
        if !rules.isEmpty {
            Section(title) {
                ForEach(rules) { rule in
                    HStack {
                        Label(rule.sidebarTitle, systemImage: rule.symbol)
                        Spacer(minLength: 4)
                        if workspace.resolved?.effective[rule.id]?.enabled == true {
                            Image(systemName: "checkmark").font(.caption.bold()).accessibilityLabel("Enabled")
                        }
                    }
                    .tag(rule.id)
                    .padding(.vertical, 2)
                    .help(rule.id)
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Button("Edit Source…", systemImage: "chevron.left.forwardslash.chevron.right") { editingSource = true }
                .disabled(workspace.busy)
            if workspace.dirty {
                Text("Unsaved changes").font(.caption).foregroundStyle(.secondary)
            }
            if workspace.projectOnly {
                Label("Project only", systemImage: "folder").font(.caption)
            }
            Spacer()
            if workspace.scanning {
                ProgressView().controlSize(.small)
                Button("Cancel Scan") { workspace.stop() }
            } else {
                Button("Preview", systemImage: "eye") { workspace.run(save: false) }
                    .help("Check this draft without changing the policy file")
                    .disabled(workspace.busy)
                Button("Save and Run", systemImage: "play.fill") { workspace.run(save: true) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(workspace.busy)
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 13)
    }
}

struct LintProgress: View {
    let text: String
    var body: some View {
        HStack(spacing: 12) {
            ProgressView().controlSize(.small)
            Text(text).fontWeight(.medium)
        }
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .shadow(color: .black.opacity(0.1), radius: 12, y: 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.04))
    }
}

struct LintSourceEditor: View {
    let workspace: LintWorkspace
    @Environment(\.dismiss) private var dismiss
    @State private var source: LintPolicySource?
    @State private var loadingError: String?
    @State private var attempt = 0
    @State private var validating = false
    @State private var failure: String?

    private var title: String {
        let format = source.map { " · \($0.format.rawValue)" } ?? ""
        return "Edit \(workspace.scope.capitalized) Policy\(format)"
    }

    var body: some View {
        NavigationStack {
            Group {
                if let editor = Binding($source) {
                    TextEditor(text: editor.text)
                        .font(.system(.body, design: .monospaced))
                        .autocorrectionDisabled()
                        .padding(12)
                } else if let loadingError {
                    ContentUnavailableView {
                        Label("Policy Unavailable", systemImage: "doc.badge.ellipsis")
                    } description: {
                        Text(loadingError)
                    } actions: {
                        Button("Retry") { attempt += 1 }
                    }
                } else {
                    LintProgress(text: "Preparing policy…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .disabled(validating)
            .navigationTitle(title)
            .navigationSubtitle(source?.format == .yaml
                                ? "Saving rewrites the policy without YAML comments."
                                : "Changes stay in the draft until you save.")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(validating)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Use Draft") {
                        guard let source else { return }
                        validating = true
                        Task {
                            defer { validating = false }
                            do {
                                try await workspace.useSource(source)
                                dismiss()
                            } catch {
                                failure = error.localizedDescription
                            }
                        }
                    }.disabled(validating || source == nil)
                }
            }
            .overlay { if validating { LintProgress(text: "Validating settings…") } }
        }
        .frame(minWidth: 600, idealWidth: 660, maxWidth: .infinity,
               minHeight: 420, idealHeight: 540, maxHeight: .infinity)
        .interactiveDismissDisabled(validating)
        .task(id: attempt) {
            loadingError = nil
            do { source = try await workspace.source() }
            catch is CancellationError {}
            catch { loadingError = error.localizedDescription }
        }
        .alert("Invalid Policy", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) { }
        } message: { Text(failure ?? "") }
    }
}
