import SwiftUI
import RxCodeCore

struct ProjectLintSheet: View {
    enum Mode: Identifiable {
        case run, settings
        var id: Self { self }
    }

    let mode: Mode
    let projectName: String
    @State var workspace: LintWorkspace
    @Environment(\.dismiss) private var dismiss
    @Environment(SettingsNavigation.self) private var navigation
    @Environment(\.openSettings) private var openSettings
    @State private var search = ""
    @State private var addingRule = false
    @State private var browsingRegistry = false
    @State private var showingResults = false
    @State private var editingSource = false
    @State private var discardAction: (() -> Void)?

    private let installation = LintInstallationModel.shared

    private var canUsePolicy: Bool { workspace.policy != nil && installation.version != nil }

    private var subtitle: String {
        if mode == .run { return projectName }
        var parts = [projectName]
        if workspace.projectOnly { parts.append("Project only") }
        if workspace.dirty { parts.append("Unsaved changes") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        @Bindable var model = workspace
        NavigationStack {
            VStack(spacing: 0) {
                if canUsePolicy {
                    if mode == .run {
                        LintResultsInspector(workspace: workspace)
                    } else {
                        settings
                    }
                } else if installation.loaded, installation.version == nil {
                    ContentUnavailableView {
                        Label("Flowcy Lint Required", systemImage: "arrow.down.circle")
                    } description: {
                        Text("Download Flowcy Lint in Settings to check files and edit rules.")
                    } actions: {
                        Button("Open Lint Settings…") {
                            navigation.open(.lint, section: nil, using: openSettings)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let issue = workspace.installationIssue {
                    ContentUnavailableView {
                        Label("Lint Unavailable", systemImage: "wrench.and.screwdriver")
                    } description: {
                        Text(issue)
                    } actions: {
                        Button("Retry") { reload() }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .disabled(workspace.busy)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ClaudeTheme.background)
            .navigationTitle(mode == .run ? "Lint" : "Lint Rules")
            .navigationSubtitle(subtitle)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { confirm { dismiss() } }
                        .keyboardShortcut(.cancelAction)
                        .disabled(workspace.status != nil)
                }
                if mode == .run, canUsePolicy {
                    ToolbarItem(placement: .confirmationAction) {
                        if workspace.scanning {
                            Button("Cancel Scan", systemImage: "stop.fill") { workspace.stop() }
                        } else {
                            Button("Run Again", systemImage: "arrow.clockwise") { workspace.run() }
                                .disabled(workspace.busy)
                                .keyboardShortcut("r")
                        }
                    }
                }
                if mode == .settings, installation.version != nil {
                    ToolbarItem {
                        Button("Rule Registry…", systemImage: "shippingbox") { browsingRegistry = true }
                            .help("Search and install rules or add sources")
                            .disabled(workspace.busy)
                    }
                }
                if mode == .settings, canUsePolicy {
                    ToolbarItem {
                        Menu {
                            Toggle("Project only", isOn: Binding(get: { workspace.projectOnly }, set: { value in
                                confirm { workspace.load(scope: "project", projectOnly: value) }
                            }))
                            .disabled(workspace.scope != "project")
                            Button("Reload Settings", systemImage: "arrow.clockwise") { confirm { reload() } }
                        } label: {
                            Label("Lint Options", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                        }.disabled(workspace.busy)
                        .help("Lint Options")
                    }
                    ToolbarItem {
                        Button("Edit Source…", systemImage: "chevron.left.forwardslash.chevron.right") {
                            editingSource = true
                        }.disabled(workspace.busy)
                    }
                    ToolbarItem {
                        if workspace.scanning {
                            Button("Cancel Scan", systemImage: "stop.fill") { workspace.stop() }
                        } else {
                            Button("Preview", systemImage: "eye") { workspace.preview() }
                                .help("Check this draft without changing the policy file")
                                .disabled(workspace.busy)
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") { workspace.save() }
                            .keyboardShortcut(.defaultAction)
                            .disabled(workspace.busy || !workspace.dirty)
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
        .frame(minWidth: mode == .run ? 650 : 960, idealWidth: mode == .run ? 800 : 1060, maxWidth: .infinity,
               minHeight: mode == .run ? 580 : 680, idealHeight: mode == .run ? 680 : 820, maxHeight: .infinity)
        .onAppear { if workspace.policy == nil { reload() } }
        .onChange(of: installation.version) { _, version in
            guard version != nil, !workspace.busy, !workspace.dirty else { return }
            if workspace.installationIssue != nil || mode == .settings { reload() }
        }
        .onChange(of: hasPreview) { _, available in
            if available { search = "" }
            showingResults = available
        }
        .onChange(of: workspace.scope) { search = "" }
        .onChange(of: addingRule) { _, presented in
            if !presented { search = "" }
        }
        .onDisappear { workspace.stop() }
        .sheet(isPresented: $browsingRegistry) {
            LintRuleRegistry(workspace: workspace, projectName: projectName) { id in
                search = ""
                showingResults = false
                workspace.selectedRule = id
            }
        }
        .sheet(isPresented: $addingRule) {
            LintRulePicker(workspace: workspace, projectName: projectName)
        }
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

    private func reload() {
        switch mode {
        case .run: workspace.run()
        case .settings: workspace.load(scope: workspace.scope, projectOnly: workspace.projectOnly)
        }
    }

    private func confirm(_ action: @escaping () -> Void) {
        if workspace.dirty { discardAction = action }
        else { action() }
    }

    private var hasPreview: Bool {
        mode == .settings && (workspace.scanning || workspace.report != nil)
    }

    private var settings: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            Group {
                if showingResults && hasPreview {
                    LintResultsInspector(workspace: workspace)
                } else if workspace.scope == "project", workspace.listedRules.isEmpty {
                    ContentUnavailableView {
                        Label("No Rules Added", systemImage: "checklist")
                    } description: {
                        Text(workspace.projectOnly
                             ? "Catalog defaults still apply."
                             : "This project uses global settings and catalog defaults.")
                    } actions: {
                        Button("Add Rule", systemImage: "plus") { addingRule = true }
                            .buttonStyle(.borderedProminent)
                            .disabled(workspace.busy || workspace.availableRules.isEmpty)
                        Button("Browse Registry…", systemImage: "shippingbox") { browsingRegistry = true }
                            .disabled(workspace.busy)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    LintRuleEditor(workspace: workspace, editSource: { editingSource = true })
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .disabled(workspace.status != nil)
    }

    private enum Destination: Hashable {
        case results
        case rule(String)
    }

    private var selection: Binding<Destination> {
        Binding(get: {
            showingResults && hasPreview ? .results : .rule(workspace.selectedRule)
        }, set: { destination in
            showingResults = destination == .results
            if case let .rule(id) = destination { workspace.selectedRule = id }
        })
    }

    private var sidebar: some View {
        let rules = workspace.listedRules.filter { $0.matches(search) }
        return VStack(spacing: 0) {
            Picker("Scope", selection: Binding(get: { workspace.scope }, set: { scope in
                confirm { workspace.load(scope: scope, projectOnly: false) }
            })) {
                Text("Global").tag("global")
                Text("Project").tag("project")
            }
            .labelsHidden().pickerStyle(.segmented)
            .disabled(workspace.busy)
            .padding(.horizontal, 14).padding(.top, 16)

            HStack(spacing: 8) {
                LintRuleSearch(search: $search)
                if workspace.scope == "project" {
                    Button("Add Rule", systemImage: "plus") { addingRule = true }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.bordered)
                        .help("Add Rule")
                        .disabled(workspace.busy || workspace.availableRules.isEmpty)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            List(selection: selection) {
                if hasPreview {
                    HStack {
                        Label("Draft Preview", systemImage: "eye")
                        Spacer()
                        if workspace.scanning {
                            if let percentage = workspace.progress?.percentage {
                                Text("\(percentage)%").monospacedDigit()
                            } else {
                                ProgressView().controlSize(.mini)
                            }
                        } else if let report = workspace.report {
                            Text(report.findings.count, format: .number).monospacedDigit()
                                .font(.callout.weight(.medium))
                        }
                    }
                    .themedListRow(Destination.results, selected: showingResults, usesAccent: false)
                }
                ruleSection("Rules", rules: rules.filter { !$0.isLanguageServer })
                ruleSection("Language Servers", rules: rules.filter(\.isLanguageServer))
            }
            // Replace the table when the scope or membership changes so AppKit
            // does not reconcile a new selection while updating the old rows.
            .id([workspace.scope] + workspace.listedRules.map(\.id))
            .listStyle(.sidebar)
            .environment(\.defaultMinListRowHeight, 29)
            .scrollContentBackground(.hidden)
            .overlay {
                if rules.isEmpty, !search.isEmpty, !hasPreview {
                    ContentUnavailableView("No Rules", systemImage: "magnifyingglass")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            Divider()
            automation
        }
        .frame(width: 282)
        .background(ClaudeTheme.sidebarBackground)
    }

    private var automation: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle("Lint after successful turn", isOn: Binding(
                get: { workspace.afterTurnSelection },
                set: { workspace.update("afterTurn", to: .bool($0)) }
            )).toggleStyle(.switch).controlSize(.small).fontWeight(.medium)
            HStack {
                let status = workspace.resolved?.afterTurn == true ? "Enabled" : "Disabled"
                let scope = workspace.resolved?.sources?["afterTurn"] ?? "catalog"
                Text("\(status) · \(scope.capitalized)").foregroundStyle(.secondary)
                if workspace.draft["afterTurn"] != nil {
                    Button("Inherit") { workspace.update("afterTurn", to: nil) }.buttonStyle(.link)
                }
            }.font(.caption)
        }
        .padding(.horizontal, 16).padding(.vertical, 13)
        .disabled(workspace.busy)
    }

    @ViewBuilder
    private func ruleSection(_ title: String, rules: [LintPolicy.Rule]) -> some View {
        if !rules.isEmpty {
            Section {
                ForEach(rules) { rule in
                    let setting = workspace.resolved?.effective[rule.id]
                    let enabled = setting?.enabled == true
                    let error = setting?.severity == "error"
                    let source = setting?.sources["enabled"] ?? "catalog"
                    HStack(spacing: 9) {
                        LintRuleIcon(rule: rule, size: 32)
                            .opacity(enabled ? 1 : 0.65)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(rule.sidebarTitle).font(.body.weight(.medium)).lineLimit(1)
                            Text("\(enabled ? "Enabled" : "Disabled") · \(source.capitalized)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if enabled {
                            let color = error ? ClaudeTheme.statusError : ClaudeTheme.statusWarning
                            Text(error ? "Error" : "Warning")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(color)
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .background(color.opacity(0.12), in: Capsule())
                                .fixedSize()
                        }
                    }
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
                    .themedListRow(Destination.rule(rule.id),
                                   selected: !showingResults && workspace.selectedRule == rule.id, usesAccent: false)
                    .help(rule.id)
                }
            } header: {
                HStack {
                    Text(title)
                    Spacer()
                    Text(rules.count, format: .number).monospacedDigit()
                }
                .foregroundStyle(ClaudeTheme.textSecondary)
                .padding(.trailing, 14)
            }
        }
    }
}

struct LintProgress: View {
    let text: String
    var completed = false
    var body: some View {
        HStack(spacing: 12) {
            if completed {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(ClaudeTheme.statusSuccess)
            } else {
                ProgressView().controlSize(.small)
            }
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
