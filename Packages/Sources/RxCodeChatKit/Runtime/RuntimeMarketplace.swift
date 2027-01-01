import RuntimeProtocol
import RxCodeCore
import SwiftUI

extension EnvironmentValues {
    /// The Mac can browse the same Git catalogs in both destinations, without importing local installs.
    @Entry public var runtimeSkillSources: [MarketplaceCustomSource] = []
}

/// A snapshot of the destination that was visible when the user chose Install.
struct RuntimeMarketplaceTarget {
    let provider: RuntimeProvider
    let status: RuntimeStatus
    let resources: [RuntimeResource]

    func installed(_ kind: RuntimeResource.Kind, slug: String) -> RuntimeResource? {
        resources.first { (kind == .mcp && status.supports(.mcpProxy) || $0.provider == provider) && $0.kind == kind && $0.marketplaceSlug == slug }
    }

    private func validate(_ kind: RuntimeResource.Kind, slug: String, name: String) throws {
        guard status.allows(.resources) else {
            throw RuntimeFailure("Agent management permission is required.")
        }
        guard name.range(of: #"\A[a-zA-Z0-9_-]{1,64}\z"#, options: .regularExpression) != nil else {
            throw RuntimeFailure("This runtime requires a name of up to 64 letters, numbers, hyphens or underscores.")
        }
        guard installed(kind, slug: slug) == nil,
              !resources.contains(where: { (kind == .mcp && status.supports(.mcpProxy) || $0.provider == provider) && $0.kind == kind && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw RuntimeFailure("A resource named \(name) already exists on this runtime. Manage it in runtime settings.")
        }
    }

    func skill(_ plugin: MarketplacePlugin, instructions: (MarketplacePlugin) async throws -> String) async throws -> RuntimeResource {
        try validate(.skill, slug: plugin.id, name: plugin.name)
        let content = try await instructions(plugin)
        return RuntimeResource(name: plugin.name, kind: .skill, provider: provider,
                               content: content, marketplaceSlug: plugin.id)
    }

    func server(_ entry: MCPMarketplaceClient.Entry, client: MCPMarketplaceClient) throws -> RuntimeResource {
        try validate(.mcp, slug: entry.slug, name: entry.serverName)
        guard status.allows(.marketplaceResources) else {
            throw RuntimeFailure("Update the Linux runtime to install servers from the marketplace.")
        }
        let record = try entry.record(client: client)
        guard status.allows(.mcpProxy) || (entry.authType == "none" && entry.fields.isEmpty) else {
            throw RuntimeFailure("Update the Linux runtime to sign in to MCP servers.")
        }
        guard (status.allows(.mcpProxy) || (record.env.isEmpty && record.headers.isEmpty)), record.cwd?.isEmpty != false else {
            throw RuntimeFailure("This server needs custom environment variables, headers or a working directory that the runtime can’t apply.")
        }
        let transport: RuntimeResource.MCPTransport
        let content: String
        switch record.transport {
        case .stdio:
            let lines = [record.command ?? ""] + record.args
            guard lines.allSatisfy({ $0.rangeOfCharacter(from: .controlCharacters) == nil }) else {
                throw RuntimeFailure("The launch command and each argument must fit on one line.")
            }
            transport = .stdio
            content = lines.joined(separator: "\n")
        case .http, .sse:
            guard let endpoint = client.webURL(record.url), endpoint.scheme == "https" else {
                throw RuntimeFailure("Remote MCP servers must use HTTPS.")
            }
            transport = record.transport == .http ? .http : .sse
            content = endpoint.absoluteString
        }
        guard status.allows(.mcpProxy) || transport.supports(provider) else {
            throw RuntimeFailure("\(provider.name) doesn’t support \(record.transport.displayNameText) servers.")
        }
        return RuntimeResource(name: record.name, kind: .mcp, provider: provider, content: content,
                               marketplaceSlug: entry.slug, mcpTransport: transport)
    }
}

struct RuntimeMarketplace: View {
    let machine: ExecutionMachine
    let kind: RuntimeResource.Kind
    let status: RuntimeStatus
    @Binding var resources: [RuntimeResource]
    @Environment(\.runtimeSkillSources) private var sources
    @State private var provider: RuntimeProvider
    @State private var connection: RuntimeMCPSetup?
    @State private var plugins: [MarketplacePlugin] = []
    @State private var loading = true
    private let skillSlug: String?
    private let search: String
    private let skills = SkillMarketplaceClient()
    private let servers = MCPMarketplaceClient()

    init(machine: ExecutionMachine, kind: RuntimeResource.Kind, status: RuntimeStatus, resources: Binding<[RuntimeResource]>, skillSlug: String? = nil,
         search: String = "") {
        self.skillSlug = skillSlug
        self.search = search
        self.machine = machine
        self.kind = kind
        self.status = status
        _resources = resources
        _provider = State(initialValue: status.installed.first ?? .codex)
    }

    var body: some View {
        let target = RuntimeMarketplaceTarget(provider: provider, status: status, resources: resources)
        let shared = kind == .mcp && status.allows(.mcpProxy)
        let destination = shared ? "all agents on \(machine.name)" : "\(provider.name) on \(machine.name)"
        switch kind {
        case .skill:
            SkillMarketplace(
                isEmbedded: false, plugins: plugins, loading: loading,
                isInstalled: { target.installed(.skill, slug: $0.id) != nil },
                status: { _ in .notInstalled },
                refresh: { await loadSkills(refresh: true) },
                install: { plugin in
                    let resource = try await target.skill(plugin, instructions: skills.instructions)
                    try await install(resource)
                },
                remove: { plugin in
                    guard let item = target.installed(.skill, slug: plugin.id) else {
                        throw RuntimeFailure("Reload the runtime to check the installed skills.")
                    }
                    _ = try await RuntimeDirectory.shared.request(.removeResource(item.id), on: machine)
                    resources.removeAll { $0.id == item.id }
                },
                destination: destination, target: AnyView(providerPicker), initialPluginID: skillSlug
            )
            .task { await loadSkills(refresh: false) }
        case .mcp:
            MCPMarketplace(client: servers, search: search, target: shared ? AnyView(Label(machine.name, systemImage: "server.rack")) : AnyView(providerPicker), action: { entry in
                if target.installed(.mcp, slug: entry.slug) != nil { return .installed }
                do {
                    let resource = try target.server(entry, client: servers)
                    if entry.needsRuntimeConnection {
                        return .authenticate { connection = .init(item: resource, entry: entry) }
                    }
                    let message = resource.mcpTransport == .stdio
                        ? "Allow \(destination) to launch this command with one argument per line?\n\n\(resource.content)"
                        : "Allow \(destination) to connect to \(resource.content)?"
                    return .install(confirmation: message)
                } catch {
                    return .unavailable(error.localizedDescription)
                }
            }, install: { entry in
                try await install(target.server(entry, client: servers))
            })
            .sheet(item: $connection) { setup in
                RuntimeMCPConnection(machine: machine, setup: setup) { resources.append($0) }
            }
        }
    }

    private var providerPicker: some View {
        Menu {
            Picker("Install on \(machine.name)", selection: $provider) {
                ForEach(status.providerChoices, id: \.self) { option in
                    Text(verbatim: option.name).tag(option)
                }
            }
            .pickerStyle(.inline)
        } label: {
            #if os(macOS)
            Label("\(provider.name) on \(machine.name)", systemImage: "server.rack")
            #else
            Label(provider.name, systemImage: "server.rack")
            #endif
        }
        .labelStyle(.titleAndIcon)
        .fixedSize()
        .accessibilityLabel("Coding agent on \(machine.name)")
        .accessibilityValue(provider.name)
        .sensoryFeedback(.selection, trigger: provider)
    }

    private func loadSkills(refresh: Bool) async {
        loading = true
        defer { loading = false }
        let catalog = await skills.fetchCatalog(customSources: sources, forceRefresh: refresh)
        if !Task.isCancelled { plugins = catalog }
    }

    private func install(_ item: RuntimeResource) async throws {
        _ = try await RuntimeDirectory.shared.request(.configure(item), on: machine)
        resources.append(item)
    }
}
