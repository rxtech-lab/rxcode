import RuntimeProtocol
import RxCodeCore
import SwiftUI

public struct RuntimeSettings<Local: View>: View {
    public enum Page { case agents, skills, mcp }
    let page: Page
    let local: () -> Local
    let directory = RuntimeDirectory.shared
    @AppStorage("runtime.settings.destination") private var destination = ""

    public init(_ page: Page, @ViewBuilder local: @escaping () -> Local) {
        self.page = page
        self.local = local
    }

    public var body: some View {
        Group {
            if destination.isEmpty {
                local()
            } else if let machine = selected {
                RemoteConfiguration(
                    machine: machine, kind: page == .agents ? nil : page == .skills ? .skill : .mcp
                )
                .id(destination + String(describing: page))
            } else {
                ContentUnavailableView(
                    "Machine unavailable", systemImage: "network.slash",
                    description: Text("This runtime is no longer paired. Choose another machine in the toolbar."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .toolbar {
            if !directory.machines.isEmpty || !destination.isEmpty {
                ToolbarSpacer(.fixed)
                ToolbarItem(placement: .primaryAction) { machinePicker }
            }
        }
        .sensoryFeedback(.selection, trigger: destination)
    }

    private var selected: ExecutionMachine? { directory.machines.first { $0.id == destination } }

    private var machinePicker: some View {
        Menu {
            Picker("Manage configuration on", selection: $destination) {
                Label("This Mac", systemImage: "desktopcomputer").tag("")
                ForEach(directory.machines) { machine in
                    Label(machine.name, systemImage: "server.rack").tag(machine.id)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label {
                if destination.isEmpty {
                    Text("This Mac")
                } else if let selected {
                    Text(verbatim: selected.name)
                } else {
                    Text("Choose Machine")
                }
            } icon: {
                Image(systemName: destination.isEmpty ? "desktopcomputer" : "server.rack")
            }
            .labelStyle(.titleAndIcon)
        }
        .help("Choose which machine to configure")
    }
}

/// Coding agents, skills or MCP servers on one paired runtime.
struct RemoteConfiguration: View {
    enum Phase: Equatable { case loading, ready, failed(String) }

    let machine: ExecutionMachine
    /// `nil` shows the coding agents themselves.
    let kind: RuntimeResource.Kind?
    /// Opens the catalog with this search once the machine has answered.
    var search: String?
    @State private var openedSearch = false
    @Environment(\.canRepairRuntime) private var canRepair
    private let directory = RuntimeDirectory.shared
    @Environment(\.runtimeMacInventory) private var inventory
    @State private var suggestions: [RuntimeMacItem] = []
    @State private var copying: RuntimeMacItem?
    @State private var connection: RuntimeMCPSetup?
    @State private var skillSlug: String?
    @State private var repair: RuntimeRepairTarget?
    @State private var phase = Phase.loading
    @State private var resources: [RuntimeResource] = []
    @State private var editing: RuntimeResource?
    @State private var browsing = false
    @State private var activity: LocalizedStringKey?
    @State private var installation: RuntimeInstallActivity?
    @State private var notice: LocalizedStringKey?
    @State private var successes = 0
    @State private var errorMessage: String?

    var body: some View {
        RemoteConfigurationContent(
            machine: machine, status: directory.statuses[machine.id], online: directory.routes[machine.id] != nil,
            kind: kind, phase: phase, resources: resources,
            suggestions: suggestions.filter { $0.missing(from: resources) }, search: search,
            suggest: suggest, signIn: signIn,
            signOut: { item in
                run(activity: "Signing out…", notice: "Signed out") {
                    _ = try await directory.request(.connectMCP(item, credentials: nil, revision: try item.revision()), on: machine)
                }
            },
            retry: { Task { await reload() } },
            repair: canRepair ? { repair = .init(machine: machine, failure: $0) } : nil,
            add: add, browse: { browsing = true },
            edit: { editing = $0 },
            remove: { resource in
                run(.removeResource(resource.id), activity: "Removing \(resource.name)…", notice: "\(resource.name) removed")
            },
            account: { provider, action in
                run(.account(provider, action), activity: "Updating account…", notice: "Account selected")
            },
            install: { provider, version in
                let installer = RuntimeInstaller(
                    machine: machine.name,
                    installed: directory.statuses[machine.id]?.installed.contains(provider) == true,
                    request: { try await directory.request($0, on: machine) })
                run(activity: "Installing \(provider.name)", notice: "\(provider.name) is up to date") {
                    installation = .init()
                    try await installer.install(provider, version: version) { installation?.progress = $0 }
                    installation?.refreshing = true
                }
            },
            uninstall: { client in
                let installer = RuntimeInstaller(machine: machine.name, installed: true,
                    request: { try await directory.request($0, on: machine) })
                run(activity: "Uninstalling \(client.name)…", notice: "\(client.name) uninstalled") {
                    try await installer.uninstall(client.id)
                }
            }
        )
        .disabled(activity != nil)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if kind != nil || directory.statuses[machine.id]?.clients == nil {
                    Button("Reload", systemImage: "arrow.clockwise") { Task { await reload() } }
                        .help("Reload")
                        .disabled(phase == .loading || activity != nil)
                }
                if let kind {
                    Menu {
                        MarketplaceAddActions(browse: { browsing = true }, manual: add)
                    } label: {
                        Label(kind == .skill ? "Add Skill…" : "Add MCP Server…", systemImage: "plus")
                    }
                    .help(kind == .skill ? "Add Skill…" : "Add MCP Server…")
                    .disabled(phase != .ready || activity != nil)
                }
            }
        }
        .runtimeFeedback(activity: activity, notice: $notice, successes: successes, installation: installation)
        .task { await reload() }
        .runtimeRepair($repair)
        .onChange(of: repair == nil) { _, closed in if closed { Task { await reload() } } }
        .sensoryFeedback(.selection, trigger: browsing) { $1 }
        .sheet(item: $copying, onDismiss: { Task { await reload() } }) { item in
            if let kind { inventory?.copySheet(machineID: machine.id, kind: kind, sourceID: item.id) }
        }
        .sheet(item: $connection) { setup in
            RuntimeMCPConnection(machine: machine, setup: setup) { item in
                resources.removeAll { $0.id == item.id }
                resources.append(item)
                successes += 1
                notice = "Connected \(item.name)"
            }
        }
        .sheet(isPresented: $browsing, onDismiss: { skillSlug = nil; Task { await reload() } }) {
            if let kind, let status = directory.statuses[machine.id], status.allows(.resources) {
                RuntimeMarketplace(machine: machine, kind: kind, status: status, resources: $resources, skillSlug: skillSlug ?? search,
                                   search: search ?? "")
            } else {
                ContentUnavailableView("Runtime unavailable", systemImage: "network.slash")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .runtimeSize()
            }
        }
        .sheet(item: $editing) { item in
            ResourceEditor(machine: machine, item: item) {
                run(.configure($0), activity: "Saving \($0.name)…", notice: "\($0.name) saved")
            }
        }
        .sensoryFeedback(.error, trigger: errorMessage) { $1 != nil }
        .alert(
            "Configuration on \(machine.name)",
            isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
        ) {
            if canRepair {
                Button("Fix with Agent…") { repair = .init(machine: machine, failure: errorMessage) }
            }
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func suggest(_ item: RuntimeMacItem) {
        guard let kind else { return }
        if let slug = item.slug {
            if kind == .skill {
                skillSlug = slug
                browsing = true
            } else {
                loadServer(slug, existing: nil)
            }
        } else if item.manual {
            add()
            editing?.name = item.name
        } else {
            copying = item
        }
    }

    private func signIn(_ item: RuntimeResource) {
        if let slug = item.marketplaceSlug {
            loadServer(slug, existing: item)
        } else {
            connection = .init(item: item, existing: true)
        }
    }

    private func loadServer(_ slug: String, existing: RuntimeResource?) {
        guard let status = directory.statuses[machine.id], status.allows(.mcpProxy) else {
            errorMessage = "Update the Linux runtime to use shared MCP connections."
            return
        }
        activity = "Loading connection…"
        Task {
            defer { activity = nil }
            do {
                let client = MCPMarketplaceClient()
                let entry = try await client.detail(slug: slug)
                let target = RuntimeMarketplaceTarget(provider: existing?.provider ?? .codex, status: status,
                    resources: resources.filter { $0.id != existing?.id })
                let item = try target.server(entry, client: client)
                guard entry.slug == slug else { throw RuntimeFailure("The marketplace entry changed.") }
                if let existing {
                    guard entry.needsRuntimeConnection, existing.mcpTransport == item.mcpTransport,
                          existing.content == item.content || (item.mcpTransport == .stdio &&
                            existing.content.split(separator: "\n").dropFirst() == item.content.split(separator: "\n").dropFirst() &&
                            URL(fileURLWithPath: String(existing.content.prefix { $0 != "\n" })).lastPathComponent ==
                            String(item.content.prefix { $0 != "\n" })) else {
                        throw RuntimeFailure("The server configuration changed. Review the marketplace entry before reinstalling.")
                    }
                }
                connection = .init(item: existing ?? item, entry: entry, existing: existing != nil)
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private func add() {
        guard let kind else { return }
        editing = .init(name: "", kind: kind, provider: directory.statuses[machine.id]?.installed.first ?? .codex, content: "")
    }

    private func reload() async {
        if phase != .ready { phase = .loading }
        do {
            try await directory.refresh(machine)
            guard directory.statuses[machine.id]?.allows(kind == nil ? .clients : .resources) == true else {
                throw RuntimeFailure("This runtime does not allow this device to manage these settings.")
            }
            if let kind {
                resources =
                    try await directory.request(.resources, on: machine).resources?.filter { $0.kind == kind } ?? []
            }
            phase = .ready
            if search != nil, kind != nil, !openedSearch {
                openedSearch = true
                browsing = true
            }
            do {
                suggestions = try await (inventory?.items(for: kind) ?? []).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            } catch {
                suggestions = []
                if !Task.isCancelled { errorMessage = "Couldn’t load suggestions from this Mac." }
            }
        } catch { if !Task.isCancelled { phase = .failed(error.localizedDescription) } }
    }

    private func run(_ command: RuntimeCommand, activity: LocalizedStringKey, notice: LocalizedStringKey) {
        run(activity: activity, notice: notice) { _ = try await directory.request(command, on: machine) }
    }

    private func run(
        activity: LocalizedStringKey, notice: LocalizedStringKey, operation: @escaping () async throws -> Void
    ) {
        guard self.activity == nil else { return }
        self.notice = nil
        self.activity = activity
        Task {
            defer {
                self.activity = nil
                installation = nil
            }
            do {
                try await operation()
                await reload()
                self.notice = notice
                successes += 1
            } catch { errorMessage = error.localizedDescription }
        }
    }
}

/// Renders from plain values, so it can be shown without a connection.
struct RemoteConfigurationContent: View {
    let machine: ExecutionMachine
    let status: RuntimeStatus?
    let online: Bool
    let kind: RuntimeResource.Kind?
    let phase: RemoteConfiguration.Phase
    let resources: [RuntimeResource]
    var suggestions: [RuntimeMacItem] = []
    var search: String?
    var suggest: (RuntimeMacItem) -> Void = { _ in }
    var signIn: (RuntimeResource) -> Void = { _ in }
    var signOut: (RuntimeResource) -> Void = { _ in }
    var retry: () -> Void = {}
    var repair: ((String) -> Void)?
    var add: () -> Void = {}
    var browse: () -> Void = {}
    var edit: (RuntimeResource) -> Void = { _ in }
    var remove: (RuntimeResource) -> Void = { _ in }
    var account: (RuntimeProvider, RuntimeAccountAction) -> Void = { _, _ in }
    var install: (RuntimeProvider, String?) -> Void = { _, _ in }
    var uninstall: (RuntimeClient) -> Void = { _ in }
    @State private var signingOut: RuntimeResource?
    @State private var removing: RuntimeResource?
    @State private var installing: RuntimeProvider?

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .confirmationDialog("Sign out of \(signingOut?.name ?? "") for all agents on \(machine.name)?",
                isPresented: Binding(get: { signingOut != nil }, set: { if !$0 { signingOut = nil } }),
                titleVisibility: .visible, presenting: signingOut) { item in
                    Button("Sign Out", role: .destructive) { signOut(item) }
                }
            .confirmationDialog(
                "Remove \(removing?.name ?? "") from \(machine.name)?",
                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                titleVisibility: .visible, presenting: removing
            ) { resource in
                Button("Remove", role: .destructive) { remove(resource) }
            }
            .confirmationDialog(
                "Install the latest \(installing?.name ?? "") with npm on \(machine.name)?",
                isPresented: Binding(get: { installing != nil }, set: { if !$0 { installing = nil } }),
                titleVisibility: .visible, presenting: installing
            ) { provider in
                Button("Install") { install(provider, nil) }
            }
    }

    @ViewBuilder private var content: some View {
        switch phase {
        case .loading:
            ProgressView("Loading \(machine.name)…")
        case .failed(let reason):
            ContentUnavailableView {
                Label("Can't load \(machine.name)", systemImage: "network.slash")
            } description: {
                Text(reason)
            } actions: {
                Button("Try Again", action: retry).buttonStyle(.glassProminent).buttonBorderShape(.capsule)
                if let repair {
                    Button("Fix with Agent…") { repair(reason) }.runtimeGlassButton()
                }
            }
        case .ready:
            if let kind {
                if resources.isEmpty && suggestions.isEmpty { empty(kind) } else { list(kind) }
            } else {
                if let status, let clients = status.clients {
                    RuntimeClientsView(machine: machine, clients: clients, architecture: status.architecture,
                        installing: status.installation?.finished == false, reload: retry, account: account, install: install,
                        uninstall: uninstall, local: suggestions, search: search)
                } else {
                    providers
                }
            }
        }
    }

    private var providers: some View {
        Form {
            Section { MachineHeader(machine: machine, status: status, online: online) }
            Section {
                ForEach(RuntimeProvider.allCases.filter {
                    RuntimeCatalog.npmProviders.contains($0) || status?.installed.contains($0) == true
                }, id: \.self) { provider in
                    let installed = status?.installed.contains(provider) == true
                    let running = status?.installation?.finished == false
                    let active = running && status?.installation?.provider == provider
                    HStack(spacing: 12) {
                        ProviderIcon(provider: provider)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(provider.name).fontWeight(.medium)
                            Text(active ? "Installing…" : installed ? "Installed" : "Not installed")
                                .font(.callout)
                                .foregroundStyle(installed && !active ? ClaudeTheme.statusSuccess : Color.secondary)
                        }
                        Spacer()
                        if RuntimeCatalog.npmProviders.contains(provider) {
                            Button(installed ? "Update…" : "Install…") { installing = provider }
                                .runtimeGlassButton()
                                .disabled(running)
                                .accessibilityLabel(
                                    installed ? Text("Update \(provider.name)") : Text("Install \(provider.name)"))
                        }
                    }
                    .padding(.vertical, 4)
                }
            } header: {
                Text("Coding Agents")
            } footer: {
                Text("Update the runtime on \(machine.name) to enable paired sign-in, account switching and the ACP registry.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
    }

    private func list(_ kind: RuntimeResource.Kind) -> some View {
        Form {
            Section { MachineHeader(machine: machine, status: status, online: online) }
            if !resources.isEmpty {
                Section(kind == .skill ? "Skills" : "MCP Servers") {
                    ForEach(resources) { resource in
                        HStack(spacing: 12) {
                            RuntimeIcon(symbol: kind == .skill ? "sparkles" : "point.3.connected.trianglepath.dotted")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(resource.name).fontWeight(.medium)
                                if kind == .mcp && status?.allows(.mcpProxy) == true {
                                    Text(resource.mcpConnectionID != nil ? "All agents · Sign-in configured" :
                                         resource.mcpRequiresSignIn == true ? "Sign-in required" : "All agents")
                                        .font(.callout).foregroundStyle(.secondary)
                                } else {
                                    Text(resource.provider.name).font(.callout).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if !resource.enabled { Text("Disabled").font(.callout).foregroundStyle(.secondary) }
                            let supportsSignIn = kind == .mcp && status?.allows(.mcpProxy) == true &&
                                (resource.mcpRequiresSignIn == true || (resource.marketplaceSlug == nil &&
                                 (resource.mcpTransport == .http || resource.mcpTransport == .sse)))
                            if supportsSignIn && resource.mcpConnectionID == nil {
                                Button("Sign In…") { signIn(resource) }.buttonStyle(.bordered)
                            }
                            Menu {
                                if supportsSignIn && resource.mcpConnectionID != nil {
                                    Button("Sign In Again…", systemImage: "person.crop.circle") { signIn(resource) }
                                    Button("Sign Out…", systemImage: "rectangle.portrait.and.arrow.right") { signingOut = resource }
                                }
                                Button("Edit…", systemImage: "pencil") { edit(resource) }
                                Button("Remove…", systemImage: "trash", role: .destructive) { removing = resource }
                            } label: {
                                Label("Actions for \(resource.name)", systemImage: "ellipsis").labelStyle(.iconOnly)
                            }
                            .menuIndicator(.hidden)
                            .runtimeGlassButton()
                            .fixedSize()
                        }
                        .padding(.vertical, 4)
                    }
                }
            } else {
                Section {
                    HStack {
                        Button("Browse Marketplace…", systemImage: "storefront", action: browse)
                            .buttonStyle(.borderedProminent)
                        Spacer()
                        Button("Add Manually…", action: add).buttonStyle(.bordered)
                    }
                }
            }
            if !suggestions.isEmpty {
                Section {
                    ForEach(suggestions) { item in
                        HStack(spacing: 12) {
                            if kind == .mcp { MCPMarketplaceIcon(url: item.icon, size: 32) }
                            else { RuntimeIcon(symbol: "sparkles") }
                            Text(item.name).fontWeight(.medium)
                            Spacer()
                            Button(item.manual && item.slug == nil ? "Set Up…" : "Install…") { suggest(item) }
                                .buttonStyle(.bordered)
                                .accessibilityLabel("Install \(item.name) on \(machine.name)")
                        }.padding(.vertical, 4)
                    }
                } header: {
                    Label("Installed on this Mac", systemImage: "desktopcomputer")
                } footer: {
                    if kind == .mcp && status?.supports(.mcpProxy) != true {
                        Text("Update the Linux runtime to install servers for all agents and sign in.")
                    } else {
                        Text(kind == .mcp ? "Install on \(machine.name) for all agents. Sign in separately on this runtime."
                             : "Choose a skill to install on \(machine.name).")
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func empty(_ kind: RuntimeResource.Kind) -> some View {
        ContentUnavailableView {
            if kind == .skill {
                Label("No skills yet", systemImage: "sparkles")
            } else {
                Label("No MCP servers yet", systemImage: "point.3.connected.trianglepath.dotted")
            }
        } description: {
            if kind == .skill {
                Text("Skills are standing instructions for agents running on \(machine.name).")
            } else {
                Text("MCP servers give agents on \(machine.name) access to more tools.")
            }
        } actions: {
            Button("Browse Marketplace…", systemImage: "storefront", action: browse)
                .buttonStyle(.glassProminent).buttonBorderShape(.capsule)
            Button("Add Manually…", action: add).runtimeGlassButton()
        }
    }
}

/// Uses the app's provider artwork, with a symbol where the app has none.
struct ProviderIcon: View {
    let provider: RuntimeProvider
    var iconURL: String?

    var body: some View {
        #if os(macOS)
        switch provider {
        case .codex: AgentClientIconTile(glyph: .asset("CodexProvider"))
        case .claude: AgentClientIconTile(glyph: .asset("ClaudeProvider"))
        case .opencode, .acp: AgentClientIconTile(glyph: .remote(iconURL))
        }
        #else
        if let artwork {
            artwork.resizable()
                // The Codex mark is plain white, so draw it in the text color.
                .renderingMode(provider == .codex ? .template : .original)
                .scaledToFit().foregroundStyle(.primary).padding(6)
                .frame(width: 34, height: 34)
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 9))
                .accessibilityHidden(true)
        } else {
            RuntimeIcon(symbol: provider == .opencode ? "terminal" : "chevron.left.forwardslash.chevron.right")
        }
        #endif
    }

    #if os(iOS)
    private var artwork: Image? {
        let name: String
        switch provider {
        case .codex: name = "CodexProvider"
        case .claude: name = "ClaudeProvider"
        case .opencode, .acp: return nil
        }
        return UIImage(named: name).map(Image.init(uiImage:))
    }
    #endif
}

private struct ResourceEditor: View {
    @Environment(\.dismiss) var dismiss
    let machine: ExecutionMachine
    @State var item: RuntimeResource
    let save: (RuntimeResource) -> Void
    var body: some View {
        NavigationStack {
            Form {
                Section(machine.name) {
                    TextField("Name", text: $item.name)
                    if item.kind == .mcp && RuntimeDirectory.shared.statuses[machine.id]?.allows(.mcpProxy) == true {
                        LabeledContent("Access", value: "All agents")
                        Picker("Transport", selection: Binding(get: { item.mcpTransport ?? .stdio }, set: { item.mcpTransport = $0 })) {
                            Text("Command (stdio)").tag(RuntimeResource.MCPTransport.stdio)
                            Text("Streamable HTTP").tag(RuntimeResource.MCPTransport.http)
                            Text("SSE").tag(RuntimeResource.MCPTransport.sse)
                        }
                        .disabled(item.marketplaceSlug != nil)
                    } else {
                        Picker("Provider", selection: $item.provider) {
                            ForEach(RuntimeDirectory.shared.statuses[machine.id]?.providerChoices ?? RuntimeProvider.allCases, id: \.self) { Text($0.name).tag($0) }
                        }
                    }
                    Toggle("Enabled", isOn: $item.enabled)
                }
                Section(contentTitle) {
                    TextEditor(text: $item.content).font(.body.monospaced()).frame(minHeight: 150)
                        #if os(iOS)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        #endif
                    if item.kind == .mcp {
                        Text("Keep credentials out of server settings. For HTTPS servers, choose Sign In after saving.")
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(item.kind == .skill ? "Runtime Skill" : "Runtime MCP Server")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        save(item)
                        dismiss()
                    }.disabled(item.name.isEmpty || item.content.isEmpty)
                }
            }
        }.runtimeSize()
    }

    private var contentTitle: LocalizedStringKey {
        if item.kind == .skill { return "Standing instructions included on each turn" }
        switch item.mcpTransport {
        case .http: return "HTTPS server URL"
        case .sse: return "HTTPS server URL for SSE"
        case .stdio, nil: return "Executable path, then one argument per line"
        }
    }
}
