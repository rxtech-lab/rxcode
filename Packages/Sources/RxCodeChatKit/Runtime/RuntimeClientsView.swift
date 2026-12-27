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
    var entries: [ACPRegistryAgent] = []
    var versions: [RuntimeProvider: String] = [:]
    var unavailable = false

    static func compatible(_ entry: ACPRegistryAgent, architecture: String) -> Bool {
        let platform = architecture == "arm64" ? "linux-aarch64" : "linux-x86_64"
        let source = entry.distribution
        guard RuntimeProvider(rawValue: "acp:" + entry.id) != nil, entry.id != "opencode" else { return false }
        return source.binary?[platform] != nil
            || source.npx.flatMap { ACPPackageVersion.npx($0.package, version: entry.version) } != nil
            || source.uvx.flatMap { ACPPackageVersion.uvx($0.package, version: entry.version) } != nil
    }

    static func fetch(architecture: String) async -> Self {
        var result = Self()
        await withTaskGroup(of: (RuntimeProvider?, Data?).self) { group in
            for id in RuntimeProvider.allCases.map(Optional.some) + [nil] {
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
                    result.entries = registry.agents.filter { compatible($0, architecture: architecture) }
                    for entry in result.entries { result.versions[.acp(entry.id)] = entry.version }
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
    var fetchCatalog: (String) async -> RuntimeCatalog = { await RuntimeCatalog.fetch(architecture: $0) }
    @State private var catalog = RuntimeCatalog()
    @State private var checking = false
    @State private var showingCatalog = false
    @State private var adding: RuntimeClient?
    @State private var signingIn: RuntimeClient?
    @State private var updating: RuntimeClient?
    @State private var revision = 0

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Agent").font(.headline)
                    Text("Manage clients and accounts on \(machine.name).").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button { reload(); revision += 1 } label: {
                    if checking { ProgressView().controlSize(.small) }
                    else { Image(systemName: "arrow.clockwise") }
                }
                .help("Refresh agents and check for updates")
                .accessibilityLabel("Check for Updates").disabled(checking)
                Button("Install Client…") { showingCatalog = true }
                    .buttonStyle(.borderedProminent).disabled(installing)
            }
            if clients.isEmpty {
                ContentUnavailableView("No clients installed", systemImage: "terminal",
                    description: Text("Install a coding agent on \(machine.name) to get started."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 8) { ForEach(clients) { row($0) } }
                }
            }
        }
        .padding()
        .task(id: revision) {
            checking = true
            let response = await fetchCatalog(architecture)
            guard !Task.isCancelled else { return }
            catalog = response
            checking = false
        }
        .sheet(isPresented: $showingCatalog) {
            RuntimeCatalogSheet(machine: machine, catalog: catalog, checking: checking,
                installed: Set(clients.map(\.id)), retry: { revision += 1 }, install: install)
        }
        .sheet(item: $adding) { client in
            RuntimeAddAccount(machine: machine, client: client) { name in account(client.id, .add(name)) }
        }
        .sheet(item: $signingIn, onDismiss: reload) { client in
            RuntimeSignIn(machine: machine, client: client)
        }
        .confirmationDialog("Update \(updating?.name ?? "") on \(machine.name)?",
            isPresented: Binding(get: { updating != nil }, set: { if !$0 { updating = nil } }),
            titleVisibility: .visible, presenting: updating) { client in
                Button("Update") { install(client.id, client.id.npmPackage == nil ? catalog.versions[client.id] : nil) }
            }
    }

    private func row(_ client: RuntimeClient) -> some View {
        let latest = catalog.versions[client.id]
        return AgentSettingsCard {
            ProviderIcon(provider: client.id)
        } content: {
            HStack(spacing: 6) {
                Text(verbatim: client.name).font(.system(size: ClaudeTheme.size(13), weight: .semibold))
                if let version = client.version { AgentClientTag(text: "v" + version, monospaced: true) }
            }
            AgentClientStatusLabel(text: client.configured ? String(localized: "Sign-in configured", bundle: .module)
                : String(localized: "Installed", bundle: .module), color: client.configured ? ClaudeTheme.statusSuccess : .secondary)
            Text(verbatim: client.path).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
        } trailing: {
            Menu {
                Picker("Account", selection: Binding(get: { client.active }, set: { account(client.id, .select($0)) })) {
                    Text("Default").tag(UUID?.none)
                    ForEach(client.accounts) { Text(verbatim: $0.name).tag(Optional($0.id)) }
                }.pickerStyle(.inline)
                Divider()
                Button("Add Account…", systemImage: "plus") { adding = client }
            } label: {
                AgentAccountLabel(name: client.accountName)
            }
            .menuIndicator(.hidden).buttonStyle(.plain)
            .accessibilityLabel("Switch \(client.name) account")
            if let latest, AgentRuntimeVersion.isUpdate(latest, for: client.version) {
                AgentUpdateButton(version: latest) { updating = client }.disabled(installing)
            } else if !client.configured {
                Button("Sign In…") { signingIn = client }.controlSize(.small)
            }
            Menu("Manage…") {
                Button("Sign In…") { signingIn = client }
                Button("Add Account…") { adding = client }
                Divider()
                Button("Update…") { updating = client }
                    .disabled(installing || (client.id.npmPackage == nil && latest == nil))
            }.controlSize(.small).fixedSize()
        }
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

private struct RuntimeCatalogSheet: View {
    @Environment(\.dismiss) private var dismiss
    let machine: ExecutionMachine
    let catalog: RuntimeCatalog
    let checking: Bool
    let installed: Set<RuntimeProvider>
    let retry: () -> Void
    let install: (RuntimeProvider, String?) -> Void
    @State private var search = ""
    @State private var selected: RuntimeProvider?

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    Text("Command-line agents").font(.headline)
                    ForEach(RuntimeProvider.allCases.filter { matches($0.name) }, id: \.self) { provider in
                        row(provider, provider.name, provider.npmPackage ?? "")
                    }
                    Text("ACP registry").font(.headline).padding(.top, 8)
                    if checking { ProgressView("Loading registry…") }
                    else if catalog.unavailable {
                        ContentUnavailableView("Registry unavailable", systemImage: "network.slash")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ForEach(catalog.entries.filter { matches($0.name + " " + $0.id + " " + $0.description) }) {
                            row(.acp($0.id), $0.name, $0.description)
                        }
                    }
                }.padding()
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
            ProviderIcon(provider: id)
        } content: {
            HStack {
                Text(verbatim: name).font(.headline)
                if let version = catalog.versions[id] { AgentClientTag(text: "v" + version, monospaced: true) }
            }
            Text(verbatim: detail).lineLimit(2).font(.caption).foregroundStyle(.secondary)
        } trailing: {
            if installed.contains(id) {
                Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(ClaudeTheme.statusSuccess)
            } else {
                Button("Install…") { selected = id }.controlSize(.small)
            }
        }
    }
}
