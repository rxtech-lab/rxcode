import RuntimeProtocol
import RxCodeCore
import SwiftUI

struct RuntimeAvatar: View {
    let agent: RuntimeAgent
    let machine: ExecutionMachine
    var size: CGFloat = 36
    var activity: AgentActivity = .idle

    var body: some View {
        RemoteAgentAvatar(contact: RemoteAgentContact(machine: machine, agent: agent, status: nil, isConnected: true),
                          size: size, activity: activity)
    }
}

struct MachineAgents: View {
    let machine: ExecutionMachine
    let agents: [RuntimeAgent]
    let runs: [RuntimeRun]
    let reload: () async -> Void
    @State private var returning = false
    @State private var editing: RuntimeAgent?
    @Environment(\.remoteProfileEditor) private var editor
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
                                if manage, editor != nil {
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
            editor?(RemoteAgentContact(machine: machine, agent: agent, status: status, isConnected: true))
        }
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
