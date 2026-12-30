import AgentManagementUI
import RxCodeChatKit
import RxAgentManagement
import RxAuthSwift
import RxCodeCore
import SwiftUI

/// Edits a hosted profile using the signed-in Flowcy account.
struct CloudAgentProfileEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var agent: CloudAgentContact?
    @State private var selectedPane = AgentSettingsPane.profile
    @State private var name: String
    @State private var bio: String
    @State private var instructions: String
    @State private var modelID: String
    @State private var status: String
    @State private var avatarPrompt: String
    @State private var generateOnCreate = true
    @State private var flowcyTools = true
    @State private var studio = false
    @State private var models: [CloudAgentModelOption] = []
    @State private var modelLoadError: String?
    @State private var section: ManagementSection?
    @State private var confirmsDeletion = false
    @State private var action = CloudProfileAction()

    let api: CloudAgentClient
    let onSaved: () async -> Void

    let fromSetup: Bool
    let onCreated: ((CloudAgentContact) -> Void)?

    private enum ManagementSection: String, Identifiable, CaseIterable {
        case events = "Events"
        case email = "Email"
        case mcp = "Tools & MCP"
        case memory = "Memory"
        case notebook = "Notebook"
        case schedules = "Schedules"
        case apps = "Apps"

        var id: Self { self }

        var capacity: AgentCapacity {
            switch self {
            case .events: .events
            case .email: .email
            case .mcp: .mcp
            case .memory: .memory
            case .notebook: .notebook
            case .schedules: .schedules
            case .apps: .apps
            }
        }

        var icon: String {
            switch self {
            case .events: "bell"
            case .email: "envelope"
            case .mcp: "powerplug"
            case .memory: "brain"
            case .notebook: "book.closed"
            case .schedules: "calendar"
            case .apps: "square.grid.2x2"
            }
        }
    }

    init(agent: CloudAgentContact?, api: CloudAgentClient, onSaved: @escaping () async -> Void,
         fromSetup: Bool = false, onCreated: ((CloudAgentContact) -> Void)? = nil) {
        self.fromSetup = fromSetup
        self.onCreated = onCreated
        _agent = State(initialValue: agent)
        _name = State(initialValue: agent?.name ?? "")
        _bio = State(initialValue: agent?.bio ?? "")
        _instructions = State(initialValue: agent?.instructions ?? "")
        _modelID = State(initialValue: agent?.modelId ?? "")
        _status = State(initialValue: agent?.status == "paused" ? "paused" : "active")
        _avatarPrompt = State(initialValue: agent?.avatarPrompt ?? "")
        self.api = api
        self.onSaved = onSaved
    }

    var body: some View {
        AgentProfileSettingsSheet(
            isNew: agent == nil, panes: [.profile, .models, .behavior] + (agent == nil ? [.capabilities] : (fromSetup ? [] : [.manage])),
            selection: $selectedPane, canSave: cloudOptional(name) != nil, save: save
        ) {
            switch selectedPane {
            case .profile:
                if let agent {
                    AgentIdentitySection(name: $name, avatar: agent.managedAgent(api: api).avatar,
                                         tint: ClaudeTheme.accent, previewsMotion: agent.avatarLive2D != nil || agent.avatarSticker != nil,
                                         email: agent.mailbox?.address)
                    Section {
                        LabeledContent("Portrait", value: agent.avatarStatus.replacingOccurrences(of: "_", with: " ").capitalized)
                        if let error = agent.avatarError, agent.avatarStatus == "failed" {
                            Text(error).font(.caption).foregroundStyle(.secondary)
                        }
                    } header: {
                        HStack {
                            Text("Appearance")
                            Spacer()
                            Button("Avatar Studio…", systemImage: "person.crop.square") { studio = true }
                                .buttonStyle(.borderless)
                        }
                    }
                } else {
                    Section("Profile") { TextField("Name", text: $name) }
                    Section("Avatar") {
                        Toggle("Generate a Live2D avatar", isOn: $generateOnCreate)
                        if generateOnCreate {
                            TextField("Character description", text: $avatarPrompt, axis: .vertical)
                        }
                    }
                }

            case .models:
                Section("Model Selection") { modelPicker }
            case .behavior:
                Section("Behavior") {
                    if agent != nil {
                        Picker("Status", selection: $status) {
                            Text("Active").tag("active")
                            Text("Paused").tag("paused")
                        }
                    }
                    TextField("Bio", text: $bio, axis: .vertical).lineLimit(2...4)
                    TextField("Instructions", text: $instructions, axis: .vertical).lineLimit(3...8)
                }
            case .capabilities:
                FlowcyToolsSection(enabled: $flowcyTools, api: api)
            case .manage:
                if agent != nil && !fromSetup {
                    Section("Manage") {
                        ForEach(ManagementSection.allCases.filter { agent?.allows($0.capacity) == true }) { item in
                            Button {
                                section = item
                            } label: {
                                HStack {
                                    Label(item.rawValue, systemImage: item.icon)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    if agent?.allows(.archiveAgent) == true || agent?.capacities == nil {
                        Section {
                            Button("Archive Agent…", role: .destructive) { confirmsDeletion = true }
                        }
                    }
                }
            case .voice, .servers:
                EmptyView()
            }
        }
        .cloudProfileAction(action)
        .task { await loadModels() }
        .task(id: isGenerating) {
            guard let agentID = agent?.id, isGenerating else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(3))
                    let updated = try await api.getAgent(agentId: agentID)
                    try Task.checkCancellation()
                    self.agent = updated
                    if !isGenerating {
                        await onSaved()
                        return
                    }
                } catch {
                    if !Task.isCancelled {
                        action.error = error.localizedDescription
                    }
                    return
                }
            }
        }
        .sheet(isPresented: $studio) {
            if let agent { AgentAvatarStudio(cloud: agent, api: api, onUpdated: refreshContact) }
        }
        .sheet(item: $section) { section in
            if let agent {
                switch section {
                case .events: AgentEventsSheet(agent: agent, api: api)
                case .email: CloudAgentMailboxView(agent: agent, api: api, onUpdated: refreshContact)
                case .mcp: CloudAgentMCPView(agent: agent, api: api, onUpdated: refreshContact)
                case .memory: CloudAgentMemoryView(agent: agent, api: api)
                case .notebook: CloudAgentNotebookView(agent: agent, api: api)
                case .apps: DesktopAgentApps(owner: "cloud:" + agent.id)
                case .schedules: CloudAgentSchedulesView(agent: agent, api: api)
                }
            }
        }
        .confirmationDialog("Archive \(agent?.name ?? "agent")?", isPresented: $confirmsDeletion) {
            Button("Archive Agent", role: .destructive) {
                guard let agent else { return }
                action.perform("Archiving agent…") {
                    try await api.deleteAgent(agentId: agent.id)
                    await onSaved()
                    dismiss()
                }
            }
        } message: {
            Text("The agent will be removed from your contacts.")
        }
    }

    private func refreshContact() async {
        if let id = agent?.id, let updated = try? await api.getAgent(agentId: id) { agent = updated }
        await onSaved()
    }

    private var isGenerating: Bool {
        agent?.avatarStatus == "queued" || agent?.avatarStatus == "generating"
    }

    private var modelPicker: some View {
        Group {
            Picker("Model", selection: $modelID) {
                Text("Flowcy Default").tag("")
                if !modelID.isEmpty && !models.contains(where: { $0.id == modelID }) {
                    Text(modelID).tag(modelID)
                }
                ForEach(models, id: \.id) { model in
                    Text(model.provider.map { "\(model.name) (\($0))" } ?? model.name)
                        .tag(model.id)
                }
            }
            if let modelLoadError {
                LabeledContent("Models", value: modelLoadError)
                Button("Reload Models") { Task { await loadModels(forceRefresh: true) } }
            }
        }
    }

    private func loadModels(forceRefresh: Bool = false) async {
        do {
            models = try await api.models(forceRefresh: forceRefresh)
            modelLoadError = nil
        } catch {
            if !Task.isCancelled { modelLoadError = error.localizedDescription }
        }
    }

    private func save() {
        guard let name = cloudOptional(name) else { return }
        action.perform(agent == nil ? "Creating agent…" : "Saving agent…") {
            if let agent {
                _ = try await api.updateAgent(
                    agentId: agent.id, name: name, bio: cloudOptional(bio),
                    instructions: instructions, modelId: cloudOptional(modelID), status: status
                )
            } else {
                let created = try await api.createAgent(
                    name: name, bio: cloudOptional(bio), instructions: instructions,
                    modelId: cloudOptional(modelID),
                    avatarPrompt: generateOnCreate ? cloudOptional(avatarPrompt) : nil,
                    generateAvatar: generateOnCreate, flowcyToolsEnabled: flowcyTools
                )
                if let onCreated {
                    await onSaved()
                    onCreated(created)
                    return
                }
            }
            await onSaved()
            dismiss()
        }
    }
}
