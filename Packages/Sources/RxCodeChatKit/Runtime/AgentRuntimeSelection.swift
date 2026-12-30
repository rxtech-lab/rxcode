import Observation
import RuntimeProtocol
import RxCodeCore
import SwiftUI

extension RemoteAgentContact {
    public var machineID: String { machine.id }
    public var agentID: UUID { agent.id }

    /// Compare the runtime values before conversion creates a new subagent ID and timestamps.
    public func hasSameProfile(as other: Self) -> Bool {
        machine.id == other.machine.id && agent == other.agent
    }

    /// The editor shares appearance and behavior with a local agent. The runtime
    /// selection owns the host-specific client, model, and memory.
    public var profile: AgentProfile {
        AgentProfile(id: agent.id, name: name, symbol: agent.symbol ?? AgentProfile.defaultSymbol,
            colorHex: colorHex, petLookId: agent.petLookId,
            tone: agent.tone.flatMap(AgentTone.init(rawValue:)) ?? .friendly,
            personality: agent.personality ?? "", instructions: agent.instructions)
    }
}

/// A new agent stays a draft until the selected host accepts the profile.
@MainActor @Observable
public final class AgentRuntimeSelection {
    let directory: RuntimeDirectory
    private let original: RemoteAgentContact?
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
    public var memory = ""
    var error: String?

    public convenience init() { self.init(directory: .shared, machineID: nil) }

    public convenience init(editing contact: RemoteAgentContact) {
        self.init(directory: .shared, editing: contact)
    }

    init(directory: RuntimeDirectory, machineID: String? = nil, editing contact: RemoteAgentContact? = nil) {
        self.directory = directory
        self.original = contact
        self.machineID = contact?.machine.id ?? machineID
        provider = contact?.agent.provider ?? status?.installed.first ?? .codex
        model = contact?.agent.model ?? ""
        memory = contact?.agent.memory ?? ""
    }

    var machine: ExecutionMachine? { directory.machines.first { $0.id == machineID } }
    var status: RuntimeStatus? { machineID.flatMap { directory.statuses[$0] } }
    public var isRemote: Bool { machineID != nil }
    public var isEditing: Bool { original != nil }
    public func mailboxID(for profileID: UUID) -> UUID {
        original?.mailboxID ?? profileID
    }
    public var supportsProfile: Bool { status?.allows(.agentProfiles) == true }
    public var sharesAvatar: Bool { status?.allows(.agentAvatars) == true }
    public var sharesArtwork: Bool { sharesAvatar && status?.allows(.agentArtwork) == true }
    public var editedContact: RemoteAgentContact? { original }
    public var canDelete: Bool {
        guard let original, original.machine.id == machineID, directory.routes[original.machine.id] != nil,
              let status else { return false }
        return status.allows(.agents) && status.allows(.manageAgents) && status.allows(.deleteAgents)
    }

    var issue: String? {
        guard let machine else { return String(localized: "Choose a paired runtime.", bundle: .module) }
        if let reason = directory.statusErrors[machine.id] { return reason }
        if directory.routes[machine.id] == nil {
            if let error { return error }
            if status != nil { return String(localized: "\(machine.name) is offline.", bundle: .module) }
        }
        guard let status else { return nil }
        guard status.supports(.agents), status.supports(.manageAgents) else {
            return String(localized: "This runtime doesn’t support managing agents.", bundle: .module)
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
            if !isEditing, !status.installed.contains(provider), let installed = status.installed.first {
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
        if supportsProfile {
            agent.symbol = profile.symbol
            agent.colorHex = profile.colorHex
            agent.petLookId = profile.petLookId
            if sharesArtwork, let original {
                agent.avatarBaseline = RuntimeAvatarBaseline(look: original.agent.petLookId,
                                                              revision: original.agent.avatarRevision)
            }
            agent.tone = profile.tone.rawValue
            agent.personality = profile.personality
            agent.memory = memory.isEmpty ? nil : memory
        }
        return agent
    }

    // The model shortcut must preserve optional fields exactly, including a
    // missing tone, and any changes made while the picker was open.
    func modelDraft() throws -> RuntimeAgent {
        guard let original, let machine, machine.id == original.machineID, canSave,
              var latest = directory.agents[machine.id]?.first(where: { $0.id == original.agent.id }) else {
            throw RuntimeFailure(issue ?? String(localized: "Reopen this agent to change its model.", bundle: .module))
        }
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        latest.provider = provider
        latest.model = trimmed.isEmpty ? nil : trimmed
        if sharesArtwork {
            latest.avatarBaseline = RuntimeAvatarBaseline(look: latest.petLookId, revision: latest.avatarRevision)
        }
        return latest
    }

    public func saveModel() async throws -> RemoteAgentContact {
        guard let machine, machine.id == original?.machineID else { throw RuntimeFailure("Select an agent first.") }
        try await directory.refreshAgents(machine)
        try Task.checkCancellation()
        let agent = try modelDraft()
        return try await persist(.saveAgentProfile(agent, expectedMemory: agent.memory), agent: agent, on: machine)
    }

    public func save(_ profile: AgentProfile, artwork: Data? = nil) async throws -> RemoteAgentContact {
        let agent = draft(profile)
        guard canSave, !agent.name.isEmpty, let machine,
              original.map({ $0.machine.id == machine.id && $0.agent.id == agent.id }) ?? true else {
            throw RuntimeFailure(issue ?? String(localized: "Check the runtime, name and coding client.", bundle: .module))
        }
        let command: RuntimeCommand
        if let artwork {
            guard sharesArtwork, agent.petLookId != nil, RuntimeAvatarArtwork.accepts(artwork) else {
                throw RuntimeFailure("The selected avatar cannot be saved on this runtime.")
            }
            command = .saveAgentWithArtwork(agent, expectedMemory: original?.agent.memory, png: artwork)
        } else {
            command = .saveAgentProfile(agent, expectedMemory: original?.agent.memory)
        }
        return try await persist(command, agent: agent, on: machine)
    }

    private func persist(_ command: RuntimeCommand, agent: RuntimeAgent, on machine: ExecutionMachine) async throws -> RemoteAgentContact {
        let reply = try await directory.request(command, on: machine)
        let saved = reply.agents?.first { $0.id == agent.id } ?? agent
        return RemoteAgentContact(machine: machine, agent: saved, status: directory.statuses[machine.id], isConnected: true)
    }

    public func delete() async throws {
        guard canDelete, let original else {
            throw RuntimeFailure(String(localized: "Deleting this agent is unavailable.", bundle: .module))
        }
        _ = try await directory.request(.removeAgent(original.agent.id), on: original.machine)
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
            if selection.isEditing {
                LabeledContent("Runtime", value: selection.machine?.name ?? "")
            } else {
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
            }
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
