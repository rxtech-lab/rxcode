import AgentManagementUI
import RxCodeChatKit
import RxAgentManagement
import RxAuthSwift
import RxCodeCore
import SwiftUI

private struct AgentIdentitySection: View {
    @Binding var name: String
    let avatar: any AgentAvatar
    let tint: Color
    let previewsMotion: Bool
    let email: String?
    @State private var pose: AvatarPose = .idle

    var body: some View {
        Section {
            VStack(spacing: 12) {
                AgentManagementUI.AgentAvatarView(avatar: avatar, activity: pose, size: 110, tint: tint)
                if previewsMotion {
                    Picker("Preview", selection: $pose) {
                        Text("Idle").tag(AvatarPose.idle)
                        Text("Working").tag(AvatarPose.working)
                        Text("Done").tag(AvatarPose.celebrating)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 260)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            TextField("Name", text: $name, prompt: Text("Researcher, Planner, Inbox Helper…"))
                .accessibilityIdentifier("agent-profile-name")
            AgentProfileEmail(address: email)
        }
    }
}

enum AgentSettingsPane: Hashable {
    case profile, models, behavior, voice, capabilities, servers, manage

    var label: (title: LocalizedStringKey, icon: String) {
        switch self {
        case .profile: ("Profile", "person.crop.circle")
        case .models: ("Models", "cpu")
        case .behavior: ("Behavior", "text.bubble")
        case .voice: ("Voice Calls", "phone")
        case .capabilities: ("Capabilities", "hand.raised")
        case .servers: ("MCP Servers", "server.rack")
        case .manage: ("Manage", "gearshape")
        }
    }
}

private struct AgentProfileSettingsSheet<Detail: View>: View {
    let isNew: Bool
    let panes: [AgentSettingsPane]
    @Binding var selection: AgentSettingsPane
    let canSave: Bool
    let save: () -> Void
    @ViewBuilder let detail: () -> Detail
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationSplitView {
            VStack(alignment: .leading, spacing: 0) {
                Text(isNew ? "New Agent" : "Edit Agent")
                    .font(.headline)
                    .foregroundStyle(ClaudeTheme.textPrimary)
                    .padding(.horizontal, 18)
                    .padding(.top, 20)
                    .padding(.bottom, 8)
                List(selection: Binding($selection)) {
                    ForEach(panes, id: \.self) { pane in
                        HStack(spacing: 10) {
                            Image(systemName: pane.label.icon)
                                .foregroundStyle(pane == selection ? ClaudeTheme.accent : ClaudeTheme.textSecondary)
                                .frame(width: 18)
                            Text(pane.label.title)
                        }
                        .themedListRow(pane, selected: pane == selection, usesAccent: false)
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 8)
            }
            .background(ClaudeTheme.sidebarBackground.ignoresSafeArea())
            .navigationSplitViewColumnWidth(min: 160, ideal: 200, max: 260)
        } detail: {
            Form { detail() }
                .id(selection)
                .formStyle(.grouped)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .scrollContentBackground(.hidden)
                .background(ClaudeTheme.background.ignoresSafeArea())
                .navigationTitle(selection.label.title)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) { Button("Save", action: save).disabled(!canSave) }
                }
        }
        .frame(minWidth: 820, idealWidth: 940, minHeight: 620, idealHeight: 680, maxHeight: .infinity)
        .background(ClaudeTheme.background)
    }
}

/// Creates or edits an agent: its look, behavior and capabilities.
struct AgentProfileEditor: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State var profile: AgentProfile
    @State var selectedPane = AgentSettingsPane.profile
    @State var runtime = AgentRuntimeSelection()
    var onRemoteCreated: ((RemoteAgentContact) -> Void)?
    @State private var activity: String?
    @State private var confirmingDelete = false
    @State private var saveError: String?
    @State private var avatarSession: PetLookCreationSession?
    @State private var selectedLocalLook: String?

    private var isNew: Bool { !runtime.isEditing && state.agentProfile(id: profile.id) == nil }
    private var supportsProfile: Bool { !runtime.isRemote || runtime.supportsProfile }
    @State private var email: String?
    private var accountID: String? { state.isSignedIn ? state.rxUser?.id : nil }
    private var looks: [PetLook] { PetController.shared.looks.looks }
    private var avatar: any AgentAvatar {
        if let contact = runtime.editedContact, profile.petLookId == contact.profile.petLookId,
           selectedLocalLook == nil, let source = contact.artworkSource() {
            return source
        }
        return profile.desktopAvatar(runtimeID: runtime.machineID)
    }

    private let commonPanes: [AgentSettingsPane] = [.profile, .models, .behavior]
    private var panes: [AgentSettingsPane] {
        if runtime.isRemote { return commonPanes + (runtime.canDelete ? [.manage] : []) }
        return commonPanes + [.voice, .capabilities] + (isNew ? [] : [.servers])
    }

    private var canSave: Bool {
        activity == nil && !profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (!runtime.isRemote || runtime.canSave)
    }

    var body: some View {
        AgentProfileSettingsSheet(
            isNew: isNew, panes: panes, selection: $selectedPane, canSave: canSave, save: save
        ) {
            if (isNew || runtime.isEditing) && commonPanes.contains(selectedPane) {
                AgentRuntimePicker(selection: runtime, localName: String(localized: "This Mac"))
            }
            switch selectedPane {
            case .profile:
                AgentIdentitySection(name: $profile.name, avatar: avatar,
                                     tint: Color(hex: profile.colorHex), previewsMotion: supportsProfile, email: email)
                if supportsProfile { appearanceSettings }
            case .models:
                let sections = state.codingModelSections
                Section {
                    if runtime.isRemote {
                        RuntimeAgentModelPicker(selection: runtime, sections: sections)
                    } else {
                        AgentProfileModelPickers(profile: $profile, sections: sections)
                            .onAppear { state.refreshLocalModelCatalogs() }
                    }
                } header: {
                    Text("Model Selection")
                } footer: {
                    if !runtime.isRemote {
                        Text("Workspace Default uses \(state.taskAgentLabel(state.defaultTaskAgent())) from Settings → Tasks. Follow Agent uses the current conversation model for new subagents. Existing threads keep their model.")
                    }
                }
                if !runtime.isRemote {
                    Section { AgentFallbackSettings(profile: $profile, sections: sections) }
                }
            case .behavior:
                Section {
                    if supportsProfile {
                        Picker("Tone", selection: $profile.tone) {
                            ForEach(AgentTone.allCases, id: \.self) { Text($0.displayName).tag($0) }
                        }
                    }
                    TextField("Role and standing instructions", text: $profile.instructions, prompt: Text("What this agent is for and how it should work"), axis: .vertical)
                        .lineLimit(3...8)
                    if supportsProfile {
                        TextField("Personality", text: $profile.personality, prompt: Text("How it talks and behaves"), axis: .vertical)
                            .lineLimit(2...6)
                    }
                } header: {
                    Text("Behavior")
                } footer: {
                    if !runtime.isRemote {
                        Text("The first line of the instructions tells teammates what this agent is good at, so they know when to ask it for help.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                if runtime.isRemote && supportsProfile {
                    Section {
                        TextField("Facts and preferences", text: $runtime.memory, axis: .vertical).lineLimit(3...10)
                    } header: { Text("Memory") } footer: {
                        Text("Shared with this agent on every run. Keep credentials out of these notes.")
                    }
                }

            case .voice:
                Section {
                    Picker("Voice mode", selection: $profile.voiceMode) {
                        ForEach(AgentVoiceMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    .accessibilityIdentifier("agent-voice-mode")
                    Toggle("Call paired phones", isOn: $profile.callsPhone)
                        .help("Lets this agent ring your iPhone with a voice call from its conversation.")
                        .accessibilityIdentifier("agent-calls-phone")
                } header: {
                    Text("Voice Calls")
                } footer: {
                    if profile.voiceMode == .codexRealtime {
                        Text("Talk directly with Codex using live audio.")
                    } else {
                        Text("Your Mac transcribes your speech, sends it to this agent’s chat model, and reads its reply aloud.")
                    }
                }

                if profile.callsPhone {
                    CallCalendarAvailabilitySection()
                }

            case .capabilities:
                Section("Capabilities") {
                    Toggle("Notify paired phones", isOn: $profile.notifiesPhone)
                    Toggle("Allow computer use", isOn: $profile.computerUse.isEnabled)
                    if profile.computerUse.isEnabled {
                        Picker("Computer use", selection: $profile.computerUse.mode) {
                            ForEach(AgentComputerUseMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
                        }
                        TextField("Fallback model", text: $profile.computerUse.openSourceModel)
                    }
                }
            case .servers:
                AgentMCPServersSection(agentID: AppState.mcpAgentID(provider: .localAgent, profileID: profile.id))
            case .manage:
                if runtime.canDelete {
                    Section {
                        Button("Delete Agent…", role: .destructive) { confirmingDelete = true }
                    }
                }
            }
        }
        .disabled(activity != nil)
        .interactiveDismissDisabled(activity != nil)
        .overlay {
            if let activity { PetActionStatusOverlay(message: activity) }
        }
        .confirmationDialog("Delete \(profile.displayName)?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete Agent", role: .destructive) {
                perform(String(localized: "Deleting agent…")) { try await runtime.delete() }
            }
        } message: {
            Text("This removes the profile, schedules and hooks. Files and conversation history remain on Linux.")
        }
        .alert("Could Not Update Agent", isPresented: Binding(
            get: { saveError != nil }, set: { if !$0 { saveError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: { Text(saveError ?? "") }
        .task(id: accountID) {
            email = nil
            guard !isNew, let accountID else { return }
            let api = state.makeCloudAPI(accountID: accountID)
            let info = try? await api.localMailbox(agentID: runtime.mailboxID(for: profile.id))
            if !Task.isCancelled { email = info?.mailbox?.address }
        }
        .sheet(item: $avatarSession) { session in
            AgentAvatarStudio(local: profile, session: session, save: saveLook)
        }
    }

    private func save() {
        guard canSave else { return }
        guard runtime.isRemote else {
            state.upsertAgent(profile)
            dismiss()
            return
        }
        perform(String(localized: "Saving agent…")) {
            var artwork: Data?
            if runtime.sharesArtwork, let selectedLocalLook, selectedLocalLook == profile.petLookId {
                artwork = try await PetController.shared.looks.runtimeArtwork(for: selectedLocalLook)
            }
            let contact = try await runtime.save(profile, artwork: artwork)
            onRemoteCreated?(contact)
        }
    }

    private func perform(_ message: String, operation: @escaping @MainActor () async throws -> Void) {
        activity = message
        Task {
            defer { activity = nil }
            do {
                try await operation()
                dismiss()
            } catch { saveError = error.localizedDescription }
        }
    }

    private func saveLook(_ look: PetLook) throws {
        try PetController.shared.looks.save(look, selectForDesktop: false)
        selectedLocalLook = look.id
        profile.petLookId = look.id
    }

    private var appearanceSettings: some View {
        Section {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 74), spacing: 10)], spacing: 10) {
                ForEach(looks) { look in
                    appearanceTile(selected: profile.petLookId == look.id, title: look.name) {
                        PetSpriteView(
                            character: look.character, state: PetState(), size: 52,
                            isAnimationActive: profile.petLookId == look.id
                        )
                        .frame(width: 52, height: 52)
                    } action: {
                        selectedLocalLook = look.id
                        profile.petLookId = look.id
                    }
                }
                appearanceTile(selected: profile.petLookId == nil, title: String(localized: "Symbol")) {
                    Image(systemName: profile.symbol)
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(Color(hex: profile.colorHex))
                        .frame(width: 52, height: 52)
                } action: {
                    profile.petLookId = nil
                }
            }
            .padding(.vertical, 4)

            if profile.petLookId == nil {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 34), spacing: 6)], spacing: 6) {
                    ForEach(AgentProfile.symbols, id: \.self) { symbol in
                        Button { profile.symbol = symbol } label: {
                            Image(systemName: symbol)
                                .font(.system(size: 14))
                                .frame(width: 32, height: 32)
                                .background(
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(profile.symbol == symbol ? Color(hex: profile.colorHex).opacity(0.2) : ClaudeTheme.surfaceSecondary)
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(symbol)
                    }
                }
            }

            LabeledContent("Color") {
                HStack(spacing: 8) {
                    ForEach(AgentProfile.palette, id: \.self) { hex in
                        Button { profile.colorHex = hex } label: {
                            Circle()
                                .fill(Color(hex: hex))
                                .frame(width: 20, height: 20)
                                .overlay(Circle().strokeBorder(.white, lineWidth: profile.colorHex == hex ? 2 : 0))
                                .shadow(color: profile.colorHex == hex ? Color(hex: hex).opacity(0.6) : .clear, radius: 3)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(hex)
                        .accessibilityAddTraits(profile.colorHex == hex ? .isSelected : [])
                    }
                }
            }
        } header: {
            HStack {
                Text("Appearance")
                Spacer()
                Button("Avatar Studio…", systemImage: "person.crop.square") {
                    avatarSession = PetLookCreationSession.studio(for: profile, base: looks.first { $0.id == profile.petLookId },
                                                                  runtimeID: runtime.machineID)
                }
                .buttonStyle(.borderless)
            }
        } footer: {
            if runtime.isRemote && !runtime.sharesAvatar {
                Text("This runtime saves the avatar choice on this Mac only.")
            } else if runtime.sharesArtwork, let id = profile.petLookId, !PetLook.builtins.contains(where: { $0.id == id }) {
                if selectedLocalLook == id {
                    Text("Saving shares a compact animation with the runtime. The original artwork stays on this Mac.")
                } else if runtime.editedContact?.artworkSource() == nil && looks.contains(where: { $0.id == id }) {
                    Text("Select this look again and save to share its animation with your other devices.")
                }
            } else if runtime.isRemote, let id = profile.petLookId, !PetLook.builtins.contains(where: { $0.id == id }) {
                Text("Other devices show the symbol unless they have this custom look installed.")
            }
        }
    }

    private func appearanceTile<Preview: View>(
        selected: Bool,
        title: String,
        @ViewBuilder preview: () -> Preview,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                preview()
                Text(title)
                    .font(.system(size: 11))
                    .lineLimit(1)
                    .foregroundStyle(selected ? ClaudeTheme.textPrimary : ClaudeTheme.textSecondary)
            }
            .padding(6)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(selected ? Color(hex: profile.colorHex).opacity(0.16) : ClaudeTheme.surfaceSecondary.opacity(0.6))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(selected ? Color(hex: profile.colorHex) : .clear, lineWidth: 1.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Screen sharing and control from paired phones.
struct AgentRemoteAccessView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Share screen with paired phones", isOn: Binding(get: { state.agentRemoteAccess.allowsViewing }, set: { value in
                        if value { _ = ComputerControl.requestScreenRecordingAccess() }
                        state.setAgentRemoteAccess(.init(allowsViewing: value, allowsControl: state.agentRemoteAccess.allowsControl))
                    }))
                    Toggle("Allow paired phones to control this Mac", isOn: Binding(get: { state.agentRemoteAccess.allowsControl }, set: { value in
                        if value { _ = ComputerControl.hasAccessibilityAccess(prompt: true) }
                        state.setAgentRemoteAccess(.init(allowsViewing: state.agentRemoteAccess.allowsViewing, allowsControl: value))
                    }))
                    .disabled(!state.agentRemoteAccess.allowsViewing)
                } footer: {
                    Text("Lets you watch agents that use the computer, and take over, from the RxCode app on your phone.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Remote Access")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .frame(minWidth: 470, minHeight: 440, maxHeight: .infinity)
    }
}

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
