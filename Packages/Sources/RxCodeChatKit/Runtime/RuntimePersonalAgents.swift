import RuntimeProtocol
import RxCodeCore
import SwiftUI

struct RuntimeAvatar: View {
    let agent: RuntimeAgent
    let machine: ExecutionMachine
    var size: CGFloat = 36

    var body: some View {
        RemoteAgentAvatar(contact: RemoteAgentContact(machine: machine, agent: agent, status: nil, isConnected: true),
                          size: size)
    }
}

struct MachineAgents: View {
    let machine: ExecutionMachine
    let agents: [RuntimeAgent]
    let runs: [RuntimeRun]
    let reload: () async -> Void
    @State private var returning = false
    @State private var editing: RuntimeAgent?
    @State private var notice: LocalizedStringKey?
    @State private var successes = 0
    private var status: RuntimeStatus? { RuntimeDirectory.shared.statuses[machine.id] }
    private var manage: Bool { status?.allows(.manageAgents) == true }

    var body: some View {
        Group {
            if agents.isEmpty {
                ContentUnavailableView {
                    Label("No agents on \(machine.name)", systemImage: "person.crop.circle")
                } description: {
                    if !manage {
                        Text("Ask a runtime administrator to grant Agents access in Device Access.")
                    } else if status?.installed.isEmpty == true {
                        Text("Install a client in Coding Agents on this runtime first.")
                    } else {
                        Text("Choose this runtime when creating an agent in the Agents tab.")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Form {
                    Section(machine.name) {
                        ForEach(agents) { agent in
                            HStack {
                                NavigationLink {
                                    RuntimeChat(machine: machine, agent: agent, workspace: nil,
                                        initial: Self.latest(agent, runs: runs))
                                } label: {
                                    HStack(spacing: 12) {
                                        RuntimeAvatar(agent: agent, machine: machine)
                                        VStack(alignment: .leading) {
                                            Text(agent.name).font(.headline)
                                            Text([agent.provider.name, agent.model].compactMap { $0 }.joined(separator: " · "))
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .disabled(status?.allows(.conversations) != true)
                                if manage {
                                    Button("Edit", systemImage: "pencil") { editing = agent }
                                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                                }
                            }
                        }
                    }
                }.formStyle(.grouped)
            }
        }
        .navigationTitle("Agents")
        .task {
            if returning { await reload() }
            returning = true
        }
        .toolbar {
            ToolbarItem {
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await reload() } }
            }
        }
        .sheet(item: $editing) { agent in
            RuntimeProfileEditor(machine: machine, original: agent) { saved in
                notice = saved == nil ? "Agent deleted" : "Agent saved"
                successes += 1
            }
        }
        .runtimeFeedback(activity: nil, notice: $notice, successes: successes)
    }

    static func latest(_ agent: RuntimeAgent, runs: [RuntimeRun]) -> RuntimeRun? {
        let parents = Set(runs.compactMap { $0.submission.parent })
        return runs.last { run in
            run.submission.agent == agent.id && run.submission.workspace == nil && run.automationID == nil
                && run.submission.provider == agent.provider && run.submission.model == agent.model
                && !parents.contains(run.id) && (run.phase.active || run.session != nil)
        }
    }
}

struct RuntimeProfileEditor: View {
    @Environment(\.dismiss) private var dismiss
    let machine: ExecutionMachine
    let original: RuntimeAgent
    private let previewStatus: RuntimeStatus?
    private var status: RuntimeStatus? { previewStatus ?? RuntimeDirectory.shared.statuses[machine.id] }
    private var canEdit: Bool { status?.allows(.agents) == true && status?.allows(.manageAgents) == true }
    let saved: (RuntimeAgent?) -> Void
    @State private var name: String
    @State private var instructions: String
    @State private var provider: RuntimeProvider
    @State private var model: String
    @State private var tone: String
    @State private var personality: String
    @State private var memory: String
    @State private var symbol: String
    @State private var color: String
    @State private var busy = false
    @State private var deleting = false
    @State private var error: String?

    init(machine: ExecutionMachine, original: RuntimeAgent, status: RuntimeStatus? = nil,
         saved: @escaping (RuntimeAgent?) -> Void) {
        self.machine = machine
        self.original = original
        self.previewStatus = status
        self.saved = saved
        _name = State(initialValue: original.name)
        _instructions = State(initialValue: original.instructions)
        _provider = State(initialValue: original.provider)
        _model = State(initialValue: original.model ?? "")
        _tone = State(initialValue: original.tone ?? "")
        _personality = State(initialValue: original.personality ?? "")
        _memory = State(initialValue: original.memory ?? "")
        _symbol = State(initialValue: original.symbol ?? AgentProfile.defaultSymbol)
        _color = State(initialValue: original.colorHex ?? AgentProfile.palette[0])
    }

    private var profile: RuntimeAgent {
        var value = RuntimeAgent(id: original.id, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            instructions: instructions, provider: provider, model: model.isEmpty ? nil : model)
        if status?.allows(.agentProfiles) == true {
            value.symbol = symbol
            value.colorHex = color
            value.personality = personality
            value.tone = tone.isEmpty ? nil : tone
            value.memory = memory.isEmpty ? nil : memory
        }
        return value
    }

    var body: some View {
        NavigationStack {
            Form {
                Section { LabeledContent("Runtime", value: machine.name) }
                if let status, canEdit {
                    RuntimeProfileSections(machine: machine, agent: profile, status: status, page: .all,
                        name: $name, symbol: $symbol, color: $color, provider: $provider, model: $model, tone: $tone,
                        personality: $personality, instructions: $instructions, memory: $memory)
                    if status.allows(.deleteAgents) {
                        Button("Delete Agent…", role: .destructive) { deleting = true }
                    }
                } else {
                    Text("Agent editing is unavailable on this runtime.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Edit Agent")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save(profile) }
                        .disabled(profile.name.isEmpty || !canEdit || status?.installed.contains(provider) != true)
                }
            }
            .confirmationDialog("Delete \(original.name)?", isPresented: $deleting, titleVisibility: .visible) {
                Button("Delete Agent", role: .destructive) { save(nil) }
            } message: {
                Text("This removes the profile, schedules and hooks. Files and conversation history remain on Linux.")
            }
            .task { await RemoteAgents.loadModels(on: machine) }
        }
        .runtimeOperation(busy: busy, error: $error)
        .runtimeSize()
    }

    private func save(_ value: RuntimeAgent?) {
        guard canEdit, value != nil || status?.allows(.deleteAgents) == true else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let command = value.map(RuntimeCommand.saveAgent) ?? .removeAgent(original.id)
                _ = try await RuntimeDirectory.shared.request(command, on: machine)
                saved(value)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

struct RuntimeProfileSections: View {
    let machine: ExecutionMachine
    let agent: RuntimeAgent
    let status: RuntimeStatus
    let page: RuntimeAgentFields.Page
    @Binding var name: String
    @Binding var symbol: String
    @Binding var color: String
    @Binding var provider: RuntimeProvider
    @Binding var model: String
    @Binding var tone: String
    @Binding var personality: String
    @Binding var instructions: String
    @Binding var memory: String

    var body: some View {
        if page == .all || page == .profile {
            Section {
                HStack {
                    RuntimeAvatar(agent: agent, machine: machine, size: 44)
                    TextField("Name", text: $name).accessibilityIdentifier("agent-profile-name")
                }
                if status.allows(.agentProfiles) {
                    Picker("Icon", selection: $symbol) {
                        ForEach(AgentProfile.symbols, id: \.self) { Image(systemName: $0).tag($0) }
                    }
                    HStack {
                        ForEach(AgentProfile.palette, id: \.self) { hex in
                            Button { color = hex } label: {
                                Circle().fill(Color(hex: hex)).frame(width: 23, height: 23)
                                    .overlay { if color == hex { Image(systemName: "checkmark").foregroundStyle(.white) } }
                            }.buttonStyle(.plain).accessibilityLabel(hex)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .sensoryFeedback(.selection, trigger: color)
                }
            }
        }
        if page == .all || page == .models {
            Section("Coding agent") {
                RuntimeModelFields(status: status,
                    provider: $provider, model: $model)
            }
        }
        if page == .all || page == .behavior {
            Section("Behavior") {
                if status.allows(.agentProfiles) {
                    Picker("Tone", selection: $tone) {
                        if tone.isEmpty { Text("Default").tag("") }
                        ForEach(AgentTone.allCases, id: \.self) { Text($0.displayNameText).tag($0.rawValue) }
                    }
                    TextField("Personality", text: $personality, axis: .vertical).lineLimit(2...6)
                }
                TextField("Standing instructions", text: $instructions, axis: .vertical).lineLimit(3...10)
            }
            if status.allows(.agentProfiles) {
                Section {
                    TextField("Facts and preferences", text: $memory, axis: .vertical).lineLimit(3...10)
                } header: { Text("Memory") } footer: {
                    Text("Shared with this agent on every run. Keep credentials out of these notes.")
                }
            }
        }
    }
}

extension View {
    func runtimeOperation(busy: Bool, error: Binding<String?>) -> some View {
        disabled(busy).interactiveDismissDisabled(busy)
            .overlay { if busy { ProgressView().padding(20).glassEffect() } }
            .sensoryFeedback(.error, trigger: error.wrappedValue) { $1 != nil }
            .alert("Runtime request failed", isPresented: Binding(get: { error.wrappedValue != nil },
                set: { if !$0 { error.wrappedValue = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(error.wrappedValue ?? "") }
    }
}

struct RuntimeModelFields: View {
    let status: RuntimeStatus?
    @Binding var provider: RuntimeProvider
    @Binding var model: String

    private var models: [RuntimeModel] {
        if let items = status?.catalog(provider)?.models, !items.isEmpty { return items }
        let ids: [String] = switch provider {
        case .codex: BuiltInModelIDs.fallbackCodexModels
        case .claude: BuiltInModelIDs.availableModels.filter { $0 != "default" }
        default: []
        }
        return ids.map { RuntimeModel(id: $0, name: $0) }
    }

    var body: some View {
        Picker("Client", selection: $provider) {
            ForEach(status?.providerChoices ?? RuntimeProvider.allCases, id: \.self) { option in
                Text(status?.clients?.first(where: { $0.id == option })?.name ?? option.name)
                    .tag(option).disabled(status?.installed.contains(option) != true)
            }
        }.onChange(of: provider) { model = "" }
        HStack {
            TextField("Model ID (default if empty)", text: $model)
                #if os(iOS)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                #endif
            Menu {
                Button("Default") { model = "" }
                ForEach(RuntimeModelCatalog(provider: provider, models: models).groups) { group in
                    Section(group.title ?? "") {
                        ForEach(group.models) { item in
                            Button(item.shortName) { model = item.id }
                        }
                    }
                }
            } label: { Label("Models", systemImage: "list.bullet") }
                #if os(iOS)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .frame(minWidth: 44, minHeight: 44)
                #else
                .fixedSize()
                #endif
        }
    }
}
