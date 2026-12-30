import RuntimeProtocol
import RxCodeCore
import SwiftUI

extension AgentRuntimeSelection {
    func modelSections(fallback: [AgentModelSection]) -> [AgentModelSection] {
        guard let machine, let status else { return [] }
        return RemoteAgents.sections(on: machine, status: status,
            codex: fallback.filter { $0.provider == .codex }.flatMap(\.models),
            claude: fallback.filter { $0.provider == .claudeCode }.flatMap(\.models))
    }

    var modelKey: String {
        get {
            guard let machineID else { return "" }
            let id = RemoteAgentSelection(machineID: machineID, client: provider, model: model).id
            return AgentModel.key(for: id, provider: .remote)
        }
        set {
            let prefix = AgentModel.key(for: "", provider: .remote)
            guard newValue.hasPrefix(prefix), let choice = RemoteAgentSelection(String(newValue.dropFirst(prefix.count))),
                  choice.machineID == machineID, status?.installed.contains(choice.client) == true else { return }
            provider = choice.client
            model = choice.model ?? ""
        }
    }
}

public struct RuntimeAgentModelPicker: View {
    @Bindable private var selection: AgentRuntimeSelection
    private let sections: [AgentModelSection]
    @State private var retrying = false
    @State private var error: String?

    public init(selection: AgentRuntimeSelection, sections: [AgentModelSection]) {
        self.selection = selection
        self.sections = sections
    }

    public var body: some View {
        let choices = selection.modelSections(fallback: sections)
        let status = selection.status
        let client = status?.clients?.first { $0.id == selection.provider }?.name ?? selection.provider.name
        let loading = error == nil && status?.models?.contains(where: \.loading) == true
        let catalog = status?.catalog(selection.provider)
        if let machine = selection.machine, status != nil {
            AgentModelPicker(title: "Agent model", selection: $selection.modelKey, sections: choices,
                missingLabel: selection.model.isEmpty ? client : "\(client) · \(selection.model)") { EmptyView() }
                .accessibilityIdentifier("agent-model")
                .task(id: machine.id) { await load(machine) }
            if loading || retrying {
                ProgressView("Loading models…").controlSize(.small)
            }
            if let error {
                Text(error).foregroundStyle(.secondary)
            }
            if !loading && !retrying {
                if catalog?.requiresSignIn == true {
                    HStack {
                        Label("Not signed in", systemImage: "person.crop.circle.badge.exclamationmark")
                            .foregroundStyle(.secondary)
                        Spacer()
                        reloadButton(machine)
                            #if os(iOS)
                            .buttonStyle(.borderless)
                            #endif
                    }
                    .fixedSize(horizontal: false, vertical: true)
                } else if error != nil || catalog?.models.isEmpty != false {
                    reloadButton(machine)
                }
            }
            DisclosureGroup("Custom model ID") {
                TextField(client, text: $selection.model, prompt: Text("Client default"))
                    #if os(iOS)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    #endif
            }
        }
    }

    private func reloadButton(_ machine: ExecutionMachine) -> some View {
        Button("Reload Models", systemImage: "arrow.clockwise") {
            Task {
                retrying = true
                defer { retrying = false }
                await load(machine, reloading: selection.provider)
            }
        }
        .sensoryFeedback(.selection, trigger: retrying) { $1 }
    }

    private func load(_ machine: ExecutionMachine, reloading provider: RuntimeProvider? = nil) async {
        error = nil
        do {
            try await RemoteAgents.loadModels(on: machine, directory: selection.directory, reloading: provider)
        } catch {
            if !Task.isCancelled, selection.machineID == machine.id { self.error = error.localizedDescription }
        }
    }
}
