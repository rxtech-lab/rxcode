import RuntimeProtocol
import RxCodeCore
import SwiftUI

extension AgentRuntimeSelection {
    func modelSections(fallback: [AgentModelSection]) -> [AgentModelSection] {
        guard let machine, let status else { return [] }
        func native(_ provider: AgentProvider, _ ids: [String]) -> [AgentModel] {
            let models = fallback.filter { $0.provider == provider }.flatMap(\.models)
            return models.isEmpty ? ids.map { AgentModel(provider: provider, id: $0, displayName: $0) } : models
        }
        return RemoteAgents.sections(on: machine, status: status,
            codex: native(.codex, BuiltInModelIDs.fallbackCodexModels),
            claude: native(.claudeCode, BuiltInModelIDs.availableModels))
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
    @State private var reload = 0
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
                .task(id: "\(selection.machineID ?? ""):\(reload)") {
                    error = nil
                    do {
                        // A cached status may have been read before sign-in or installation.
                        if machine.relay != nil || machine.direct != nil {
                            try await selection.directory.refresh(machine)
                        }
                        try Task.checkCancellation()
                        try await RemoteAgents.loadModels(on: machine, directory: selection.directory)
                    } catch {
                        if !Task.isCancelled { self.error = error.localizedDescription }
                    }
                }
            if loading {
                ProgressView("Loading models…").controlSize(.small)
            }
            if let error {
                Text(error).foregroundStyle(.secondary)
            }
            if !loading && (error != nil || catalog?.models.isEmpty != false) {
                Button("Reload Models", systemImage: "arrow.clockwise") { reload += 1 }
            }
            DisclosureGroup("Custom model ID") {
                TextField(client, text: $selection.model, prompt: Text("Client default"))
                    #if os(iOS)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    #endif
            }
        }
    }
}
