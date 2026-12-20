import RxCodeCore
import SwiftUI

struct LintRuleRegistry: View {
    let workspace: LintWorkspace
    let projectName: String
    let onConfigure: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var sources: [LintRegistrySource] = []
    @State private var fetcher = "official"
    @State private var query = ""
    @State private var page = 1
    @State private var retry = 0
    @State private var result: LintRegistryPage?
    @State private var error: String?
    @State private var action: RegistryAction?
    @State private var installedRule: String?

    private struct Search: Equatable {
        let fetcher: String
        let query: String
        let page: Int
        let retry: Int
    }

    private var selected: LintRegistrySource? { sources.first { $0.name == fetcher } }

    var body: some View {
        let search = Search(fetcher: fetcher, query: query, page: page, retry: retry)
        NavigationStack {
            VStack(spacing: 0) {
                filters
                Divider()
                results.frame(maxWidth: .infinity, maxHeight: .infinity)
                if let result {
                    Divider()
                    footer(result)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Rule Registry")
            .navigationSubtitle("\(projectName) · \(workspace.scope.capitalized) settings")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                ToolbarItem {
                    Button("Refresh", systemImage: "arrow.clockwise") {
                        sources = []
                        retry += 1
                    }.help("Refresh sources and rules")
                }
                ToolbarItem {
                    Button("Add Source…", systemImage: "plus") { action = .add }
                        .help("Add a registry or GitHub release")
                        .disabled(workspace.dirty || sources.isEmpty)
                }
            }
        }
        .frame(minWidth: 630, idealWidth: 730, maxWidth: .infinity,
               minHeight: 470, idealHeight: 620, maxHeight: .infinity)
        .task(id: search) { await load(search) }
        .sheet(item: $action, onDismiss: {
            if let installedRule { configure(installedRule) }
        }) { action in
            LintRegistryChange(workspace: workspace, action: action) { updated, name in
                sources = updated
                select(name)
            } installed: { id in
                installedRule = id
            }
        }
    }

    private func configure(_ id: String) {
        onConfigure(id)
        dismiss()
    }

    private func select(_ name: String) {
        result = nil
        query = ""
        page = 1
        fetcher = name
        retry += 1
    }

    private var filters: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 12) {
                LintRuleSearch(search: Binding(get: { query }, set: { query = $0; page = 1 }))
                Picker("Source", selection: Binding(get: { fetcher }, set: select)) {
                    if sources.isEmpty { Text(fetcher.capitalized).tag(fetcher) }
                    ForEach(sources) { source in
                        Text(source.title).tag(source.name)
                    }
                }
                .labelsHidden().frame(maxWidth: 200)
                .disabled(sources.isEmpty)
                .help(selected?.address ?? "Rule source")
                if let selected, selected.scope == workspace.scope, selected.location != "official" {
                    Button("Remove Source…", systemImage: "trash") { action = .remove(selected) }
                        .labelStyle(.iconOnly)
                        .help("Remove \(selected.title)")
                        .disabled(workspace.dirty)
                }
            }
            if workspace.dirty {
                Label("Save your edits before installing rules or changing sources.", systemImage: "pencil")
                    .font(.callout).foregroundStyle(.secondary)
            } else if let selected, selected.location != "official" {
                Text("\(selected.scope.capitalized) · \(selected.address)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
            }
        }
        .padding(.vertical, 12).padding(.horizontal, 18)
    }

    @ViewBuilder private var results: some View {
        if let error {
            ContentUnavailableView {
                Label("Registry Unavailable", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button("Retry") { retry += 1 }
            }
        } else if let result, let selected {
            if result.items.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                List(result.items) { item in
                    HStack(spacing: 14) {
                        LintRuleIcon(rule: item.rule, size: 40)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.rule.title).font(.headline).lineLimit(1)
                            if let description = item.description ?? item.rule.summary {
                                Text(description).foregroundStyle(.secondary).lineLimit(2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Text("\(item.id) · \(item.version) · \(item.languageNames)")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 12)
                        if let settings = workspace.draft["rules"]?[item.id],
                           settings["sha256"]?.stringValue == item.sha256,
                           (settings["fetcher"]?.stringValue ?? "official") == selected.name {
                            Button("Configure") { configure(item.id) }
                        } else {
                            Button(item.installed == true ? "Add…" : "Install…") {
                                action = .install(item, selected)
                            }
                            .help(item.installed == true ? "Add this cached rule to the policy" : "Review and install \(item.id)")
                            .disabled(workspace.dirty)
                            .accessibilityIdentifier("install-lint-rule-\(item.id)")
                        }
                    }
                    .padding(.vertical, 10)
                }
                .id(result.page).listStyle(.inset)
            }
        } else {
            ProgressView("Loading rules…")
        }
    }

    private func footer(_ result: LintRegistryPage) -> some View {
        HStack(spacing: 12) {
            Text(result.total == 1 ? "1 rule" : "\(result.total) rules")
            Spacer()
            if result.pageCount > 1 || result.page > 1 {
                Button("Previous Page", systemImage: "chevron.left") { page -= 1 }
                    .labelStyle(.iconOnly).disabled(page <= 1)
                Text("Page \(result.page) of \(result.pageCount)").monospacedDigit()
                Button("Next Page", systemImage: "chevron.right") { page += 1 }
                    .labelStyle(.iconOnly).disabled(page >= result.pageCount)
            }
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 18).padding(.vertical, 10)
    }

    private func load(_ search: Search) async {
        result = nil
        error = nil
        do {
            if sources.isEmpty {
                let loaded = try await workspace.sources()
                try Task.checkCancellation()
                guard !loaded.isEmpty else { throw LintRunnerError(message: "No registry sources available.") }
                sources = loaded
                if selected == nil {
                    select("official")
                    return
                }
            }
            if !search.query.isEmpty { try await Task.sleep(for: .milliseconds(250)) }
            let response = try await workspace.search(fetcher: search.fetcher, query: search.query, page: search.page)
            try Task.checkCancellation()
            if response.pageCount < page { page = response.pageCount }
            else { result = response }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

private enum RegistryAction: Identifiable {
    case add
    case remove(LintRegistrySource)
    case install(LintRegistryRule, LintRegistrySource)

    var minimumHeight: CGFloat {
        switch self {
        case .add: 250
        case .remove: 200
        case .install: 455
        }
    }

    var id: String {
        switch self {
        case .add: "Add Source"
        case .remove: "Remove Source"
        case .install: "Install Rule"
        }
    }
}

private struct LintRegistryChange: View {
    let workspace: LintWorkspace
    let action: RegistryAction
    let updated: ([LintRegistrySource], String) -> Void
    let installed: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var registryURL = ""
    @State private var repo = ""
    @State private var location = "registry"
    @State private var working = false
    @State private var failure: String?

    private var source: LintRegistrySource {
        LintRegistrySource(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            location: location, scope: workspace.scope,
            url: location == "registry" ? registryURL.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
            repo: location == "release" ? repo.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        )
    }

    private var canSubmit: Bool {
        if case .add = action { return !source.name.isEmpty && !source.address.isEmpty }
        return true
    }

    var body: some View {
        NavigationStack {
            Form {
                switch action {
                case .add:
                    Section {
                        Picker("Source type", selection: $location) {
                            Text("Registry").tag("registry")
                            Text("GitHub release").tag("release")
                        }
                        TextField("Name", text: $name, prompt: Text("team"))
                        if location == "release" {
                            TextField("Repository and tag", text: $repo, prompt: Text("rxtech-lab/flowcylint:v1.0.0"))
                        } else {
                            TextField("Registry URL", text: $registryURL, prompt: Text(verbatim: "https://lint.example.org"))
                        }
                    } footer: {
                        Text("Use a trusted source. Its address will be saved in your \(workspace.scope) policy.")
                    }
                case let .remove(source):
                    Section {
                        LabeledContent("Name", value: source.title)
                        LabeledContent("Address", value: source.address)
                    } footer: {
                        Text("Remove this source from the \(workspace.scope) policy? Rules that use it must be removed first.")
                    }
                case let .install(item, source):
                    details(item, source: source)
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .disabled(working)
            .navigationTitle(action.id)
            .navigationSubtitle("\(workspace.scope.capitalized) settings")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(working)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if case .remove = action {
                        Button(action.id, role: .destructive, action: submit).disabled(working)
                    } else {
                        Button(action.id, action: submit).disabled(!canSubmit || working)
                            .keyboardShortcut(.defaultAction)
                    }
                }
            }
            .overlay {
                if working { LintProgress(text: workspace.status ?? "Updating settings…") }
            }
        }
        .frame(minWidth: 530, idealWidth: 590, maxWidth: .infinity,
               minHeight: action.minimumHeight, idealHeight: action.minimumHeight, maxHeight: .infinity)
        .interactiveDismissDisabled(working)
        .alert("Registry Update Failed", isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failure ?? "")
        }
    }

    @ViewBuilder
    private func details(_ item: LintRegistryRule, source: LintRegistrySource) -> some View {
        Section {
            HStack(spacing: 12) {
                LintRuleIcon(rule: item.rule, size: 44)
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.rule.title).font(.title3.bold())
                    Text(item.id).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            LabeledContent("Version", value: item.version)
            LabeledContent("Source", value: source.address)
            LabeledContent("Default severity", value: item.defaultSeverity.capitalized)
            if let facts = item.facts, !facts.isEmpty {
                LabeledContent("Inputs", value: facts.joined(separator: ", "))
            }
            if !item.rule.keys.isEmpty {
                LabeledContent("Options", value: item.rule.keys.joined(separator: ", "))
            }
            LabeledContent("SHA-256") {
                Text(item.sha256).font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        } footer: {
            Text("Flowcy Lint will verify this WebAssembly module and enable it in your \(workspace.scope) policy. This saves the change immediately.")
        }
    }

    private func submit() {
        guard !working else { return }
        working = true
        Task {
            defer { working = false }
            do {
                switch action {
                case .add:
                    updated(try await workspace.addSource(source), source.name)
                case let .remove(source):
                    updated(try await workspace.removeSource(source.name), "official")
                case let .install(item, source):
                    try await workspace.install(item, from: source.name)
                    installed(item.id)
                }
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
