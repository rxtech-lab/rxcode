import AgentManagementUI
import RxAgentClients
import RuntimeProtocol
import RxCodeChatKit
import RxCodeCore
import SwiftUI
import UniformTypeIdentifiers

struct RuntimeShareControl: ViewModifier {
    let kind: RuntimeResource.Kind
    @State private var showing = false

    func body(content: Content) -> some View {
        content.toolbar {
            if !RemoteAgents.machines.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button("Share to Runtime", systemImage: "square.and.arrow.up") { showing = true }
                        .help("Share to Runtime")
                }
            }
        }
        .sheet(isPresented: $showing) {
            RuntimeShareSheet(kind: kind, sessions: RemoteAgents.machines.map { PairedRuntimeSession($0) })
        }
    }
}

struct RuntimeShareSheet: View {
    let kind: RuntimeResource.Kind
    let sessions: [PairedRuntimeSession]
    let sourceID: String?
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var selectedMachine: String
    @State private var preferred: RuntimeProvider?
    @State private var plans: [RuntimeSharePlan] = []
    @State private var loading = true
    @State private var problem: String?

    init(kind: RuntimeResource.Kind, sessions: [PairedRuntimeSession], sourceID: String? = nil) {
        self.sourceID = sourceID
        self.kind = kind
        self.sessions = sessions
        _selectedMachine = State(initialValue: sessions.first?.machine.id ?? "")
    }

    private var session: PairedRuntimeSession? { sessions.first { $0.machine.id == selectedMachine && $0.isPaired } }
    private var clients: [RuntimeProvider] { session?.status?.installed ?? [] }
    private var shared: Bool { kind == .mcp && session?.status?.allows(.mcpProxy) == true }
    private var provider: RuntimeProvider? {
        shared ? .claude : preferred.flatMap { clients.contains($0) ? $0 : nil } ?? clients.first
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Destination") {
                    Picker("Machine", selection: $selectedMachine) {
                        ForEach(sessions.map(\.machine)) { Text($0.name).tag($0.id) }
                    }
                    if !shared, let provider {
                        Picker("Coding client", selection: Binding(get: { provider }, set: { preferred = $0 })) {
                            ForEach(clients, id: \.self) { Text($0.name).tag($0) }
                        }
                    }
                    LabeledContent("Scope", value: shared ? "All agents on this runtime" : "All projects and accounts for this client")
                    Text("Each item is copied once. Edits on this Mac stay here until you choose Update.")
                        .foregroundStyle(.secondary).font(.callout)
                }
                if let problem {
                    Section { Text(problem).foregroundStyle(.secondary) }
                } else if !loading {
                    Section(kind == .skill ? "Installed skills" : "Installed MCP servers") {
                        if plans.isEmpty {
                            ContentUnavailableView("No installed items", systemImage: "tray")
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        ForEach(plans) { plan in
                            if let issue = plan.problem {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(plan.source.name)
                                    Text(issue).font(.caption).foregroundStyle(.secondary)
                                }
                            } else {
                                NavigationLink(value: plan.id) {
                                    LabeledContent(plan.source.name, value: plan.current ? "Up to date" :
                                        (plan.targetID == nil ? "Copy" : "Update"))
                                }
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Share to Runtime")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem {
                    Button("Reload", systemImage: "arrow.clockwise") { Task { await reload() } }
                        .disabled(loading)
                }
            }
            .navigationDestination(for: String.self) { id in
                if let plan = plans.first(where: { $0.id == id }), let session, session.status?.allows(.resources) == true {
                    RuntimeShareReview(plan: plan, machine: session.machine.name) { action in
                        try await apply(plan, on: session, action: action)
                    }
                } else {
                    ContentUnavailableView("Item unavailable", systemImage: "lock")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .task(id: selectedMachine + "::" + (preferred?.rawValue ?? "")) { await reload() }
            .onChange(of: selectedMachine) { preferred = nil }
        }
        .frame(minWidth: 520, idealWidth: 620, maxWidth: .infinity,
               minHeight: 460, idealHeight: 560, maxHeight: .infinity)
        .overlay {
            if loading { ProgressView("Loading settings…").padding().background(.regularMaterial, in: .rect(cornerRadius: 12)) }
        }
    }

    private func sources(for provider: RuntimeProvider) async throws -> [RuntimeShareSource] {
        switch kind {
        case .skill: try await app.marketplace.runtimeSkills(for: provider)
        case .mcp: try await app.mcp.runtimeServers(for: provider)
        }
    }

    private func reload() async {
        loading = true
        problem = nil
        plans = []
        defer { if !Task.isCancelled { loading = false } }
        guard let session else { problem = "Choose a paired runtime."; return }
        let host = session.machine.id
        do {
            guard let status = try await session.request(.status).status,
                  status.allows(.resources) else { problem = "Agents permission is required on this runtime."; return }
            try Task.checkCancellation()
            guard host == selectedMachine else { return }
            guard let provider else { problem = "Install a coding client on this runtime first."; return }
            let local = try await sources(for: provider)
            guard let remote = try await session.request(.resources).resources else { throw RuntimeFailure("Missing resources") }
            try Task.checkCancellation()
            guard host == selectedMachine, provider == self.provider else { return }
            plans = local.filter { sourceID == nil || $0.id == sourceID }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map {
                RuntimeSharePlan(source: $0, machine: host, provider: provider, status: status,
                                 installed: remote, defaults: app.workspaceDefaults)
            }
        } catch {
            if !Task.isCancelled && host == selectedMachine {
                problem = "Unable to read the local or remote configuration. Check access and reload."
            }
        }
    }

    private func apply(_ plan: RuntimeSharePlan, on session: PairedRuntimeSession, action: RuntimeSharePlan.Action) async throws {
        guard plan.machine == selectedMachine, plan.provider == provider,
              let status = try await session.request(.status).status, status.allows(.resources),
              let fresh = try await sources(for: plan.provider).first(where: { $0.id == plan.id }),
              let installed = try await session.request(.resources).resources,
              plan == RuntimeSharePlan(source: fresh, machine: plan.machine, provider: plan.provider, status: status,
                                       installed: installed, defaults: app.workspaceDefaults)
        else { throw RuntimeFailure("Settings changed.") }
        try Task.checkCancellation()
        let reply = try await session.request(plan.command(action))
        if case .remove = action {
            app.workspaceDefaults.set(nil as Data?, for: plan.receiptKey)
        } else if plan.guardedEdits {
            guard let saved = reply.resources?.first else { throw RuntimeFailure("Missing acknowledgement") }
            let local: String
            if case .rollback = action { local = "" } else { local = fresh.revision }
            let receipt = RuntimeSharePlan.Receipt(id: saved.id, revision: try saved.revision(), local: local)
            app.workspaceDefaults.set(try JSONEncoder().encode(receipt), for: plan.receiptKey)
        }
        // Returning to the list reruns its task and compares the saved revision.
    }
}

struct RuntimeShareReview: View {
    let plan: RuntimeSharePlan
    let machine: String
    let apply: (RuntimeSharePlan.Action) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var removing = false
    @State private var rollingBack = false
    @State private var pickingFolder = false
    @State private var invalidFolder = false
    @State private var loadingFolder = false
    @State private var bundle: RuntimeSkillBundle?
    @State private var standalone = false
    @State private var busy = false
    @State private var failed = false
    @State private var done = false

    var body: some View {
        Form {
            Section("Destination") {
                LabeledContent("Machine", value: machine)
                if !plan.shared { LabeledContent("Coding client", value: plan.provider.name) }
                LabeledContent("Scope", value: plan.shared ? "All agents on this runtime" : "All projects and accounts")
            }
            Section("Review copy") {
                if plan.source.kind == .skill {
                    MarkdownContentView(text: plan.source.content)
                } else {
                    Text(verbatim: plan.source.content).font(.body.monospaced()).textSelection(.enabled)
                    if plan.source.transport == .stdio {
                        Text("Requires the command on the Linux PATH. The runtime checks the executable when saving. Test its dependencies in a job before relying on it.")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("The client must support this endpoint without authentication.").foregroundStyle(.secondary)
                    }
                }
            }
            if plan.source.kind == .skill {
                Section("Skill files") {
                    if !plan.needsFolder && bundle == nil {
                        Toggle("This skill works with SKILL.md alone", isOn: $standalone)
                    }
                    if plan.supportsBundles {
                        Button("Choose Matching Folder…") { pickingFolder = true }
                        if plan.needsFolder && bundle == nil {
                            Text("This skill requires companion files. Select the complete folder containing the matching SKILL.md.")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let bundle {
                        ForEach(bundle.files, id: \.path) { file in
                            Label(file.path, systemImage: file.executable ? "terminal" : "doc")
                                .font(.callout.monospaced())
                        }
                        Text("Scripts marked with a terminal icon can run on the server. Review these files before copying.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if plan.targetID != nil {
                Section {
                    if plan.canRollBack {
                        Button("Restore Previous Version") { rollingBack = true }
                    }
                    Button("Remove Copy", role: .destructive) { removing = true }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(plan.source.name)
        .navigationBarBackButtonHidden(busy || loadingFolder)
        .disabled(busy || loadingFolder)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                Label(plan.source.name, systemImage: plan.source.kind == .skill ? "doc.text" : "server.rack")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button(plan.targetID == nil ? "Copy to Runtime" : "Update Copy") { submit(.save(bundle)) }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || loadingFolder || plan.problem != nil ||
                              (bundle == nil && (plan.current || plan.needsFolder || (plan.source.kind == .skill && !standalone))))
            }
            .padding(16)
            .background(.bar)
        }
        .confirmationDialog("Remove this copy from \(machine)?", isPresented: $removing) {
            Button("Remove Copy", role: .destructive) { submit(.remove) }
        } message: { Text("This Mac’s installation will stay in place.") }
        .confirmationDialog("Restore the previous copy on \(machine)?", isPresented: $rollingBack) {
            Button("Restore Previous Version") { submit(.rollback) }
        }
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
            guard case .success(let folder) = result else { return }
            let instructions = plan.source.content
            bundle = nil
            standalone = false
            loadingFolder = true
            Task {
                defer { loadingFolder = false }
                do {
                    let checked = try await Task.detached(priority: .userInitiated) {
                        try RuntimeSkillFolder.read(folder, instructions: instructions)
                    }.value
                    guard !plan.needsFolder || checked.files.count > 1 else { throw RuntimeSkillFolder.invalid }
                    bundle = checked
                } catch { invalidFolder = true }
            }
        }
        .alert("Skill folder unavailable", isPresented: $invalidFolder) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Select a matching SKILL.md and up to 63 portable text companions totaling 512 KiB or less. Remove hidden files, links, credentials and local dependencies.")
        }
        .overlay {
            if busy || done || loadingFolder {
                Group {
                    if done { Label("Saved", systemImage: "checkmark.circle") }
                    else if loadingFolder { ProgressView("Checking files…") }
                    else { ProgressView("Applying changes…") }
                }
                .padding().background(.regularMaterial, in: .rect(cornerRadius: 12))
            }
        }
        .alert("Unable to apply changes", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Reload before trying again. Check for independent edits, missing Linux commands or a change in permissions.")
        }
    }

    private func submit(_ action: RuntimeSharePlan.Action) {
        busy = true
        Task {
            do {
                try await apply(action)
                done = true
                try? await Task.sleep(for: .milliseconds(500))
                dismiss()
            } catch {
                failed = true
                busy = false
            }
        }
    }
}

struct RuntimeMacInventory: RuntimeMacSource {
    let app: AppState

    func items(for kind: RuntimeResource.Kind?) async throws -> [RuntimeMacItem] {
        switch kind {
        case .mcp:
            return try await app.mcp.globalRecords().compactMap { record in
                guard !["rxcode-ide", "rxcode_ide", "rxcode-terminal"].contains(record.name.lowercased()) else { return nil }
                let source = RuntimeShareSource.server(record, for: .claude, authenticated: false)
                return RuntimeMacItem(id: source.id, name: record.name, slug: record.marketplace?.slug,
                    icon: record.marketplace?.iconURL, manual: source.problem != nil)
            }
        case .skill:
            return try await app.marketplace.installedSkillRecords().map { record in
                let source = RuntimeShareSource.skill(record, for: .codex)
                return RuntimeMacItem(id: source.id, name: record.skillName,
                    slug: record.marketplaceSource == nil ? nil : record.id)
            }
        case nil:
            await app.refreshAgentClientsFromView(checkUpdates: false)
            let manager = app.agentClientManager
            var providers: [RuntimeProvider] = []
            if manager.nativeInstallation(for: .codex) != nil { providers.append(.codex) }
            if manager.nativeInstallation(for: .claude) != nil { providers.append(.claude) }
            if manager.antigravity != nil { providers.append(.acp("antigravity")) }
            for profile in manager.profiles {
                if let provider = RuntimeProvider(rawValue: "acp:" + (profile.installation.registryID ?? profile.id)) {
                    providers.append(provider)
                }
            }
            return providers.map { RuntimeMacItem(id: $0.rawValue, name: $0.name, provider: $0) }
        }
    }

    func copySheet(machineID: String, kind: RuntimeResource.Kind, sourceID: String) -> AnyView {
        let sessions = RemoteAgents.machines.filter { $0.id == machineID }.map { PairedRuntimeSession($0) }
        return AnyView(RuntimeShareSheet(kind: kind, sessions: sessions, sourceID: sourceID))
    }
}
