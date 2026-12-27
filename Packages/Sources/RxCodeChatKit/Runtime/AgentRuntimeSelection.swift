import Observation
import RuntimeProtocol
import RxCodeCore
import SwiftUI

/// A new agent stays a draft until the selected host accepts the profile.
@MainActor @Observable
public final class AgentRuntimeSelection {
    let directory: RuntimeDirectory
    public var machineID: String? {
        didSet {
            guard oldValue != machineID else { return }
            provider = status?.installed.first ?? .codex
            model = ""
            memory = ""
            error = nil
        }
    }
    var provider: RuntimeProvider = .codex
    var model = ""
    var memory = ""
    var error: String?

    public convenience init() { self.init(directory: .shared, machineID: nil) }

    init(directory: RuntimeDirectory, machineID: String?) {
        self.directory = directory
        self.machineID = machineID
        provider = status?.installed.first ?? .codex
    }

    var machine: ExecutionMachine? { directory.machines.first { $0.id == machineID } }
    var status: RuntimeStatus? { machineID.flatMap { directory.statuses[$0] } }
    public var isRemote: Bool { machineID != nil }

    var issue: String? {
        guard let machine else { return String(localized: "Choose a paired runtime.", bundle: .module) }
        if let reason = directory.statusErrors[machine.id] { return reason }
        if directory.routes[machine.id] == nil {
            if let error { return error }
            if status != nil { return String(localized: "\(machine.name) is offline.", bundle: .module) }
        }
        guard let status else { return nil }
        guard status.supports(.agents), status.supports(.manageAgents) else {
            return String(localized: "This runtime doesn’t support creating agents.", bundle: .module)
        }
        guard status.allows(.agents), status.allows(.manageAgents) else {
            return String(localized: "Ask an administrator for Projects and Agents access on \(machine.name).", bundle: .module)
        }
        if status.installed.isEmpty {
            return String(localized: "Install a coding client on \(machine.name) first.", bundle: .module)
        }
        return nil
    }

    public var canSave: Bool {
        guard let machine, directory.routes[machine.id] != nil, issue == nil else { return false }
        return status?.installed.contains(provider) == true
    }

    func prepare() async {
        guard let machine else { return }
        error = nil
        do {
            if directory.routes[machine.id] == nil || status == nil {
                try await directory.refresh(machine)
            }
            guard !Task.isCancelled, machine.id == machineID, let status else { return }
            if !status.installed.contains(provider), let installed = status.installed.first {
                provider = installed
                model = ""
            }
        } catch {
            if !Task.isCancelled, machine.id == machineID { self.error = error.localizedDescription }
        }
    }

    func draft(_ profile: AgentProfile) -> RuntimeAgent {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        var agent = RuntimeAgent(id: profile.id, name: profile.name.trimmingCharacters(in: .whitespacesAndNewlines),
            instructions: profile.instructions, provider: provider, model: trimmedModel.isEmpty ? nil : trimmedModel)
        if status?.allows(.agentProfiles) == true {
            agent.symbol = profile.symbol
            agent.colorHex = profile.colorHex
            agent.tone = profile.tone.rawValue
            agent.personality = profile.personality
            agent.memory = memory.isEmpty ? nil : memory
        }
        return agent
    }

    public func save(_ profile: AgentProfile) async throws -> RemoteAgentContact {
        let agent = draft(profile)
        guard canSave, !agent.name.isEmpty, let machine else {
            throw RuntimeFailure(issue ?? String(localized: "Check the runtime, name and coding client.", bundle: .module))
        }
        _ = try await directory.request(.saveAgent(agent), on: machine)
        return RemoteAgentContact(machine: machine, agent: agent, status: directory.statuses[machine.id], isConnected: true)
    }
}

public struct AgentRuntimePicker: View {
    @Bindable private var selection: AgentRuntimeSelection
    private let localName: String?
    private var machines: [ExecutionMachine] { selection.directory.machines }

    public init(selection: AgentRuntimeSelection, localName: String?) {
        self.selection = selection
        self.localName = localName
    }

    public var body: some View {
        Section {
            Picker("Runtime", selection: $selection.machineID) {
                if let localName {
                    Label(localName, systemImage: "desktopcomputer").tag(nil as String?)
                } else if selection.machineID == nil {
                    Text("Choose Runtime").tag(nil as String?)
                }
                ForEach(machines) { machine in
                    Label(machine.name, systemImage: "server.rack").tag(Optional(machine.id))
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("agent-runtime-picker")
            .sensoryFeedback(.selection, trigger: selection.machineID)
            if selection.isRemote {
                if let issue = selection.issue {
                    Text(issue).font(.callout).foregroundStyle(.secondary)
                    if let machine = selection.machine, selection.directory.routes[machine.id] == nil {
                        Button("Retry") { Task { await selection.prepare() } }
                    }
                } else if selection.status == nil {
                    ProgressView("Connecting…")
                }
            }
        }
        .onChange(of: localName, initial: true) {
            if localName == nil && !selection.isRemote { selection.machineID = machines.first?.id }
        }
        .task(id: selection.machineID) { await selection.prepare() }
    }
}

public struct RuntimeAgentFields: View {
    public enum Page { case all, profile, models, behavior }
    @Bindable private var selection: AgentRuntimeSelection
    @Binding private var profile: AgentProfile
    private let page: Page

    public init(selection: AgentRuntimeSelection, profile: Binding<AgentProfile>, page: Page) {
        self.selection = selection
        self._profile = profile
        self.page = page
    }

    public var body: some View {
        if let machine = selection.machine, let status = selection.status, selection.issue == nil {
            RuntimeProfileSections(machine: machine, agent: selection.draft(profile), status: status, page: page,
                name: $profile.name, symbol: $profile.symbol, color: $profile.colorHex,
                provider: $selection.provider, model: $selection.model,
                tone: Binding(get: { profile.tone.rawValue }, set: { profile.tone = AgentTone(rawValue: $0) ?? .friendly }),
                personality: $profile.personality, instructions: $profile.instructions, memory: $selection.memory)
                .task(id: machine.id) { await RemoteAgents.loadModels(on: machine, directory: selection.directory) }
        }
    }
}
