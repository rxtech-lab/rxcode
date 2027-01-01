import RuntimeProtocol
import RxCodeCore
import SwiftUI

extension RuntimeStatus {
    var providerChoices: [RuntimeProvider] {
        RuntimeProvider.allCases + installed.filter { $0.npmPackage == nil }
    }
}

extension RuntimeClient {
    var accountName: String {
        accounts.first { $0.id == active }?.name ?? String(localized: "Default", bundle: .module)
    }
}

nonisolated struct RuntimeCatalog {
    // The runtime still recognizes npm OpenCode for existing installations.
    // New OpenCode installs and version checks come from the ACP registry.
    static let npmProviders: [RuntimeProvider] = [.codex, .claude]

    var entries: [ACPRegistryAgent] = []
    var versions: [RuntimeProvider: String] = [:]
    var unavailable = false

    func icon(for provider: RuntimeProvider) -> String? {
        let id: String
        switch provider {
        case .claude, .codex: return nil
        case .opencode, .acp("opencode-v2"): id = "opencode"
        case .acp(let key): id = key
        }
        return entries.first { $0.id == id }?.icon
    }

    static func compatible(_ entry: ACPRegistryAgent, architecture: String) -> Bool {
        let platform = architecture == "arm64" ? "linux-aarch64" : "linux-x86_64"
        let source = entry.distribution
        guard RuntimeProvider(rawValue: "acp:" + entry.id) != nil else { return false }
        return source.binary?[platform] != nil
            || source.npx.flatMap { ACPPackageVersion.npx($0.package, version: entry.version) } != nil
            || source.uvx.flatMap { ACPPackageVersion.uvx($0.package, version: entry.version) } != nil
    }

    mutating func load(_ registry: ACPRegistry, architecture: String) {
        let releases = registry.agents.filter { Self.compatible($0, architecture: architecture) }
        let current = releases.first { $0.id == "opencode" }
        entries = releases.filter { current == nil || $0.id != "opencode-v2" }
        for entry in releases { versions[.acp(entry.id)] = entry.version }
        if let current { versions[.acp("opencode-v2")] = current.version }
    }

    static func fetch(architecture: String) async -> Self {
        var result = Self()
        await withTaskGroup(of: (RuntimeProvider?, Data?).self) { group in
            for id in npmProviders.map(Optional.some) + [nil] {
                group.addTask {
                    let endpoint = id?.npmPackage.map { "https://registry.npmjs.org/\($0)/latest" }
                        ?? "https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json"
                    guard let url = URL(string: endpoint) else { return (id, nil) }
                    let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
                    return (id, try? await URLSession.shared.data(for: request).0)
                }
            }
            for await (id, data) in group {
                guard let data else { continue }
                if let id {
                    struct Package: Decodable { let version: String }
                    result.versions[id] = try? JSONDecoder().decode(Package.self, from: data).version
                } else if let registry = try? JSONDecoder().decode(ACPRegistry.self, from: data) {
                    result.load(registry, architecture: architecture)
                }
            }
        }
        result.unavailable = result.entries.isEmpty
        return result
    }
}

struct RuntimeClientsView: View {
    let machine: ExecutionMachine
    let clients: [RuntimeClient]
    let architecture: String
    let installing: Bool
    let reload: () -> Void
    let account: (RuntimeProvider, RuntimeAccountAction) -> Void
    let install: (RuntimeProvider, String?) -> Void
    var uninstall: (RuntimeClient) -> Void
    var local: [RuntimeMacItem] = []
    /// Opens the catalog with this search, unless a matching client is already installed.
    var search: String?
    @State private var openedSearch = false
    @State private var suggested: RuntimeProvider?
    var fetchCatalog: (String) async -> RuntimeCatalog = { await RuntimeCatalog.fetch(architecture: $0) }
    @State private var catalog = RuntimeCatalog()
    @State private var checking = false
    @State private var showingCatalog = false
    @State private var managing: RuntimeClient?
    @State private var adding: RuntimeClient?
    @State private var signingIn: RuntimeClient?
    @State private var updating: RuntimeClient?
    @State private var removing: RuntimeClient?
    @State private var revision = 0

    var body: some View {
        Group {
            if clients.isEmpty && local.isEmpty {
                page
            } else {
                ScrollView { page }
            }
        }
        .onAppear {
            guard let search, !openedSearch else { return }
            openedSearch = true
            showingCatalog = !clients.contains { $0.name.localizedCaseInsensitiveContains(search) }
        }
        .task(id: revision) {
            checking = true
            let response = await fetchCatalog(architecture)
            guard !Task.isCancelled else { return }
            catalog = response
            checking = false
        }
        .confirmationDialog("Install \(suggested?.name ?? "") on \(machine.name)?",
            isPresented: Binding(get: { suggested != nil }, set: { if !$0 { suggested = nil } }),
            titleVisibility: .visible, presenting: suggested) { provider in
                Button("Install") { install(provider, provider.npmPackage == nil ? catalog.versions[provider] : nil) }
            } message: { _ in
                Text("Install a Linux copy of this client. Sign in separately on the runtime.")
            }
        .sheet(isPresented: $showingCatalog) {
            RuntimeCatalogSheet(machine: machine, catalog: catalog, checking: checking,
                installed: Set(clients.map(\.id)), retry: { revision += 1 }, install: install, search: search ?? "")
        }
        .sheet(item: $managing) { client in
            RuntimeAccounts(machine: machine, client: client) { account(client.id, $0) }
        }
        .sheet(item: $adding) { client in
            RuntimeAddAccount(machine: machine, client: client) { name in account(client.id, .add(name)) }
        }
        .sheet(item: $signingIn, onDismiss: reload) { client in
            RuntimeSignIn(machine: machine, client: client)
        }
        .confirmationDialog("Uninstall \(removing?.name ?? "") from \(machine.name)?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible, presenting: removing) { client in
                Button("Uninstall", role: .destructive) { uninstall(client) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Accounts, settings and conversations will stay on the server.")
            }
        .sensoryFeedback(.warning, trigger: removing?.id) { $1 != nil }
        .confirmationDialog("Update \(updating?.name ?? "") on \(machine.name)?",
            isPresented: Binding(get: { updating != nil }, set: { if !$0 { updating = nil } }),
            titleVisibility: .visible, presenting: updating) { client in
                Button("Update") { install(client.id, client.id.npmPackage == nil ? catalog.versions[client.id] : nil) }
            }
    }

    private var page: some View {
        VStack(alignment: .leading, spacing: 20) {
            AgentSettingsHeader(
                subtitle: Text("Manage clients and accounts on \(machine.name)."),
                refreshing: checking, refresh: checkForUpdates
            ) {
                Button("Install Client…") { showingCatalog = true }
                    .buttonStyle(.borderedProminent).disabled(installing)
            }
            let suggestions = catalog.suggestions(local, installed: clients)
            if clients.isEmpty && suggestions.isEmpty {
                ContentUnavailableView("No clients installed", systemImage: "terminal",
                    description: Text("Install a coding agent on \(machine.name) to get started."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                if !clients.isEmpty { VStack(spacing: 8) { ForEach(clients) { row($0) } } }
                if !suggestions.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Installed on this Mac", systemImage: "desktopcomputer")
                            .font(.headline).padding(.bottom, 4)
                        ForEach(suggestions, id: \.self) { provider in
                            AgentSettingsCard {
                                ProviderIcon(provider: provider, iconURL: catalog.icon(for: provider))
                            } content: {
                                Text(catalog.entries.first { .acp($0.id) == provider }?.name ?? provider.name)
                                    .fontWeight(.medium)
                            } trailing: {
                                Button("Install…") { suggested = provider }.disabled(installing)
                                    .accessibilityLabel("Install \(provider.name) on \(machine.name)")
                            }
                        }
                    }
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func checkForUpdates() {
        reload()
        revision += 1
    }

    private func row(_ client: RuntimeClient) -> some View {
        let latest = catalog.versions[client.id]
        let update = latest.flatMap { AgentRuntimeVersion.isUpdate($0, for: client.version) ? $0 : nil }
        return AgentSettingsCard {
            ProviderIcon(provider: client.id, iconURL: catalog.icon(for: client.id))
        } content: {
            AgentClientTitle(client.name, version: client.version, tags: client.canUninstall == true ? ["Managed"] : [])
            AgentClientStatusLabel(text: client.configured ? String(localized: "Sign-in configured", bundle: .module)
                : String(localized: "Installed", bundle: .module), color: client.configured ? ClaudeTheme.statusSuccess : .secondary)
            AgentClientPath(client.path)
        } trailing: {
            accountChip(client)
            if let update {
                AgentUpdateButton(version: update) { updating = client }.disabled(installing)
            } else if !client.configured {
                Button("Sign In…") { signingIn = client }.controlSize(.small)
            }
            Menu("Manage…") {
                if client.id != .opencode {
                    if let update {
                        Button("Update to \(update)…") { updating = client }.disabled(installing)
                    } else {
                        Button("Install Latest Version…") { updating = client }
                            .disabled(installing || (client.id.npmPackage == nil && latest == nil))
                    }
                    Button("Check for Updates", action: checkForUpdates).disabled(checking)
                    Divider()
                }
                Button(client.configured ? "Sign In Again…" : "Sign In…") { signingIn = client }
                Button("Add Account…") { adding = client }
                Button("Manage Accounts…") { managing = client }
                if client.canUninstall == true {
                    Divider()
                    Button("Remove…", role: .destructive) { removing = client }.disabled(installing)
                }
            }
            .controlSize(.small)
            .fixedSize()
        }
    }

    private func accountChip(_ client: RuntimeClient) -> some View {
        Menu {
            Picker("Account", selection: Binding(get: { client.active }, set: { account(client.id, .select($0)) })) {
                Text("Default").tag(UUID?.none)
                ForEach(client.accounts) { Text(verbatim: $0.name).tag(Optional($0.id)) }
            }.pickerStyle(.inline)
            Divider()
            Button("Add Account…", systemImage: "plus") { adding = client }
            Button("Manage Accounts…", systemImage: "person.2") { managing = client }
        } label: {
            AgentAccountLabel(name: client.accountName)
        }
        #if os(macOS)
        .menuStyle(.button)
        #endif
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .help("Switch \(client.name) account")
        .accessibilityLabel("Switch \(client.name) account")
        .accessibilityValue(client.accountName)
    }
}

private struct RuntimeAccounts: View {
    @Environment(\.dismiss) private var dismiss
    let machine: ExecutionMachine
    let client: RuntimeClient
    let account: (RuntimeAccountAction) -> Void
    @State private var adding = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    row(nil, name: String(localized: "Default", bundle: .module))
                    ForEach(client.accounts) { row($0.id, name: $0.name) }
                } header: {
                    Text("\(client.name) on \(machine.name)")
                } footer: {
                    Text("Select an account for new conversations. Existing conversations keep their original account.")
                }
                Button("Add Account…", systemImage: "plus") { adding = true }
            }
            .navigationTitle("Manage Accounts")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sheet(isPresented: $adding) {
                RuntimeAddAccount(machine: machine, client: client) { name in
                    dismiss()
                    account(.add(name))
                }
            }
        }.runtimeSize()
    }

    private func row(_ id: UUID?, name: String) -> some View {
        Button {
            if client.active != id {
                dismiss()
                account(.select(id))
            }
        } label: {
            HStack {
                AgentAccountAvatar(name: name)
                Text(verbatim: name)
                Spacer()
                if client.active == id { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(client.active == id ? .isSelected : [])
    }
}

private struct RuntimeAddAccount: View {
    @Environment(\.dismiss) private var dismiss
    let machine: ExecutionMachine
    let client: RuntimeClient
    let add: (String) -> Void
    @State private var name = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Account name", text: $name)
                } footer: {
                    Text("This selects a separate \(client.name) profile on \(machine.name). Choose Sign In after adding it. Existing conversations keep their original account.")
                }
            }.formStyle(.grouped)
            .navigationTitle("Add Account")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { dismiss(); add(name) }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }.runtimeSize()
    }
}

struct RuntimeCatalogSheet: View {
    @Environment(\.dismiss) private var dismiss
    let machine: ExecutionMachine
    let catalog: RuntimeCatalog
    let checking: Bool
    let installed: Set<RuntimeProvider>
    let retry: () -> Void
    let install: (RuntimeProvider, String?) -> Void
    @State var search = ""
    @State private var selected: RuntimeProvider?

    var body: some View {
        let providers = RuntimeCatalog.npmProviders.filter { matches($0.name) }
        let entries = catalog.entries.filter { matches($0.name + " " + $0.id + " " + $0.description)
            || ($0.id == "opencode" && matches("OpenCode 2 opencode2 opencode-v2")) }
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if !providers.isEmpty {
                        Text("Command-line agents").font(.headline)
                        ForEach(providers, id: \.self) { provider in
                            row(provider, provider.name, provider.npmPackage ?? "")
                        }
                    }
                    if checking || catalog.unavailable || !entries.isEmpty {
                        Text("ACP registry").font(.headline).padding(.top, providers.isEmpty ? 0 : 8)
                    }
                    if checking { ProgressView("Loading registry…") }
                    else if catalog.unavailable {
                        ContentUnavailableView("Registry unavailable", systemImage: "network.slash")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ForEach(entries) { entry in
                            if entry.id == "opencode" {
                                row(.acp(entry.id), "OpenCode 2", "Linux binary · No npm required")
                            } else {
                                row(.acp(entry.id), entry.name, entry.description)
                            }
                        }
                    }
                }.padding()
            }
            .overlay {
                if providers.isEmpty && entries.isEmpty && !checking && !catalog.unavailable {
                    ContentUnavailableView.search(text: search)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .searchable(text: $search, prompt: "Search agents")
            .navigationTitle("Install Client")
            .toolbar {
                ToolbarItem(placement: .primaryAction) { Button("Refresh", systemImage: "arrow.clockwise", action: retry).disabled(checking) }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .confirmationDialog("Install \(selected?.name ?? "") on \(machine.name)?",
                isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } }),
                titleVisibility: .visible, presenting: selected) { id in
                    Button("Install") {
                        dismiss()
                        install(id, id.npmPackage == nil ? catalog.versions[id] : nil)
                    }
                } message: { _ in Text("Only install clients you trust. They can execute commands as your Linux user.") }
        }.runtimeSize()
    }

    private func matches(_ text: String) -> Bool { search.isEmpty || text.localizedCaseInsensitiveContains(search) }

    private func row(_ id: RuntimeProvider, _ name: String, _ detail: String) -> some View {
        AgentSettingsCard {
            ProviderIcon(provider: id, iconURL: catalog.icon(for: id))
        } content: {
            HStack {
                Text(verbatim: name).font(.headline)
                if let version = catalog.versions[id] { AgentClientTag(text: "v" + version, monospaced: true) }
            }
            Text(verbatim: detail).lineLimit(2).font(.caption).foregroundStyle(.secondary)
        } trailing: {
            if installed.contains(id) || (id == .acp("opencode") && installed.contains(.acp("opencode-v2"))) {
                Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(ClaudeTheme.statusSuccess)
            } else {
                Button("Install…") { selected = id }.controlSize(.small)
            }
        }
    }
}
