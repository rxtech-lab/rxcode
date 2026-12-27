import Foundation
import RuntimeProtocol
import RxCodeCore
import SwiftUI

/// A model picker choice that runs on a paired runtime, stored as `<runtime>::<client>::<model>`.
public nonisolated struct RemoteAgentSelection: Hashable, Sendable {
    public let machineID: String
    let client: RuntimeProvider
    /// Nil lets the client on the server choose.
    public let model: String?

    init(machineID: String, client: RuntimeProvider, model: String? = nil) {
        self.machineID = machineID
        self.client = client
        self.model = model
    }

    public init?(_ id: String?) {
        guard let parts = id?.components(separatedBy: "::"), parts.count >= 3, !parts[0].isEmpty,
              let client = RuntimeProvider(rawValue: parts[1]) else { return nil }
        let model = parts.dropFirst(2).joined(separator: "::")
        self.init(machineID: parts[0], client: client, model: model.isEmpty ? nil : model)
    }

    public var id: String { [machineID, client.rawValue, model ?? ""].joined(separator: "::") }
}

/// Paired runtimes, as the chat model picker needs them.
@MainActor
public enum RemoteAgents {
    public struct Machine: Identifiable, Hashable, Sendable {
        public let id: String
        public let name: String
        public let isConnected: Bool

        public init(id: String, name: String, isConnected: Bool) {
            self.id = id
            self.name = name
            self.isConnected = isConnected
        }
    }

    public static var machines: [Machine] {
        let directory = RuntimeDirectory.shared
        return directory.machines.map {
            .init(id: $0.id, name: $0.name, isConnected: directory.routes[$0.id] != nil)
        }
    }

    /// One section for each agent installed on each paired runtime. The runtime lists the models
    /// of its ACP clients. Codex and Claude Code offer the ones known on this device.
    public static func sections(codex: [AgentModel], claude: [AgentModel]) -> [AgentModelSection] {
        let directory = RuntimeDirectory.shared
        return sections(machines: directory.machines, statuses: directory.statuses, codex: codex, claude: claude)
    }

    static func sections(
        machines: [ExecutionMachine], statuses: [String: RuntimeStatus], codex: [AgentModel], claude: [AgentModel]
    ) -> [AgentModelSection] {
        machines.flatMap { machine -> [AgentModelSection] in
            guard let status = statuses[machine.id], status.canRunProjects else { return [] }
            return status.installed.flatMap { client -> [AgentModelSection] in
                let groups = status.catalog(client)?.groups ?? []
                let known = switch client {
                case .codex: codex
                case .claude: claude.filter { $0.id != "default" }
                case .opencode, .acp:
                    groups.filter { $0.title == nil }.flatMap(\.models).map {
                        AgentModel(provider: .remote, id: $0.id, displayName: $0.shortName)
                    }
                }
                let title = "\(machine.name) · \(clientName(client, status: status))"
                let section = "remote:\(machine.id):\(client.rawValue)"
                let standard = AgentModel(
                    provider: .remote, id: RemoteAgentSelection(machineID: machine.id, client: client).id,
                    displayName: String(localized: "Default", bundle: .module), description: title)
                return [AgentModelSection(
                    id: section, title: title, provider: .remote,
                    models: [standard] + known.map {
                        AgentModel(
                            provider: .remote,
                            id: RemoteAgentSelection(machineID: machine.id, client: client, model: $0.id).id,
                            displayName: $0.displayName, description: $0.description)
                    })] + groups.compactMap { group in
                        guard let name = group.title else { return nil }
                        return AgentModelSection(
                            id: "\(section):group:\(group.id)", title: "\(title) · \(name)", provider: .remote,
                            models: group.models.map {
                                AgentModel(
                                    provider: .remote,
                                    id: RemoteAgentSelection(machineID: machine.id, client: client, model: $0.id).id,
                                    displayName: $0.shortName, description: "\(title) · \(name)")
                            })
                    }
            }
        }
    }

    public static func label(for id: String, modelName: (AgentProvider, String) -> String) -> String {
        let directory = RuntimeDirectory.shared
        return label(for: id, machines: directory.machines, statuses: directory.statuses, modelName: modelName)
    }

    static func label(
        for id: String, machines: [ExecutionMachine], statuses: [String: RuntimeStatus],
        modelName: (AgentProvider, String) -> String
    ) -> String {
        guard let selection = RemoteAgentSelection(id) else { return id }
        let machine = machines.first { $0.id == selection.machineID }?.name
            ?? String(localized: "Remote Runtime", bundle: .module)
        let model = selection.model.map { model in
            switch selection.client {
            case .codex: modelName(.codex, model)
            case .claude: modelName(.claudeCode, model)
            case .opencode, .acp:
                statuses[selection.machineID]?.catalog(selection.client)?.models.first { $0.id == model }.map {
                    [$0.option.providerGroup?.title, $0.shortName].compactMap(\.self).joined(separator: " · ")
                } ?? model
            }
        }
        return "\(machine) · \(model ?? clientName(selection.client, status: statuses[selection.machineID]))"
    }

    private static func clientName(_ client: RuntimeProvider, status: RuntimeStatus?) -> String {
        status?.clients?.first { $0.id == client }?.name ?? client.name
    }

    /// Whether a saved choice still points at a paired runtime, connected or not.
    public static func isPaired(_ id: String) -> Bool {
        guard let selection = RemoteAgentSelection(id) else { return false }
        return RuntimeDirectory.shared.machines.contains { $0.id == selection.machineID }
    }

    /// Asks every runtime for its status at once, so an unreachable one doesn't delay the others.
    public static func refresh() async {
        await withTaskGroup(of: Void.self) { group in
            for machine in RuntimeDirectory.shared.machines {
                group.addTask { try? await RuntimeDirectory.shared.refresh(machine) }
            }
        }
    }

    /// Whether the runtime is still asking a client for its models. Only the client's
    /// default choice says so, because its other sections follow the same request.
    public static func isLoadingModels(for choice: AgentModel?) -> Bool {
        guard let choice, choice.provider == .remote, let selection = RemoteAgentSelection(choice.id),
              selection.model == nil else { return false }
        return RuntimeDirectory.shared.statuses[selection.machineID]?.catalog(selection.client)?.loading == true
    }

    /// Follows the runtimes whose clients are still listing their models. A client gets 30 seconds
    /// on the runtime, so this ends shortly after. Cancelling it leaves the runtime working.
    public static func loadModels() async {
        await withTaskGroup(of: Void.self) { group in
            for machine in RuntimeDirectory.shared.machines {
                group.addTask { await loadModels(on: machine) }
            }
        }
    }

    static func loadModels(on machine: ExecutionMachine, directory: RuntimeDirectory = .shared) async {
        for _ in 0..<35 {
            guard directory.statuses[machine.id]?.models?.contains(where: \.loading) == true else { return }
            do {
                try await Task.sleep(for: .seconds(1))
                try await directory.refresh(machine)
            } catch { return }
        }
    }

    /// Whether the runtime still needs a working copy of this project.
    public static func needsProject(_ project: UUID, for id: String) async throws -> Bool {
        guard let selection = RemoteAgentSelection(id),
              RuntimeDirectory.shared.statuses[selection.machineID]?.canRunProjects == true else { return false }
        let reply = try await request(.workspaces, on: selection.machineID)
        return reply.workspaces?.contains { $0.id == project } != true
    }

    static func request(_ command: RuntimeCommand, on id: String) async throws -> RuntimeReply {
        guard let machine = RuntimeDirectory.shared.machines.first(where: { $0.id == id }) else {
            throw RuntimeFailure(String(localized: "This runtime is no longer paired. Choose another model.", bundle: .module))
        }
        return try await RuntimeDirectory.shared.request(command, on: machine)
    }
}

extension RuntimeStatus {
    var canRunProjects: Bool {
        allows(.projects) && allows(.conversations) && !installed.isEmpty
    }

    func catalog(_ client: RuntimeProvider) -> RuntimeModelCatalog? {
        models?.first { $0.provider == client }
    }
}

extension RuntimeModel {
    var option: ACPModelOption { .init(value: id, name: name, groupName: group) }
    var shortName: String { option.shortName }
}

extension RuntimeModelCatalog {
    struct Group: Identifiable {
        let id: String
        /// Nil for the models of no particular provider.
        let title: String?
        var models: [RuntimeModel]
    }

    /// The models by provider or subscription, in the order the client lists them.
    var groups: [Group] {
        models.reduce(into: []) { groups, model in
            let group = model.option.providerGroup
            if let index = groups.firstIndex(where: { $0.id == group?.id ?? "" }) {
                groups[index].models.append(model)
            } else {
                groups.append(Group(id: group?.id ?? "", title: group?.title, models: [model]))
            }
        }
    }
}

/// Clones or links the project on the runtime behind a picker choice.
public struct RemoteProjectSetup: View {
    @Environment(\.dismiss) private var dismiss
    private let machine: ExecutionMachine?
    private let project: Project?

    public init(model: String, project: Project?) {
        let id = RemoteAgentSelection(model)?.machineID
        machine = RuntimeDirectory.shared.machines.first { $0.id == id }
        self.project = project
    }

    public var body: some View {
        if let machine, RuntimeDirectory.shared.statuses[machine.id]?.allows(.modifyProjects) == true {
            RuntimeLink(machine: machine, project: project)
        } else {
            ContentUnavailableView {
                Label("Project setup unavailable", systemImage: "lock")
            } description: {
                Text("Ask the runtime administrator to link this project or choose another runtime.")
            } actions: {
                Button("Done") { dismiss() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .runtimeSize()
        }
    }
}
