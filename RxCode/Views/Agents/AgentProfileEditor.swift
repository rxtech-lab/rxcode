import AgentManagementUI
import RxCodeChatKit
import RxAgentManagement
import RxAuthSwift
import RxCodeCore
import SwiftUI

struct AgentIdentitySection: View {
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

struct AgentProfileSettingsSheet<Detail: View>: View {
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
                        if let component = look.component {
                            Task { _ = try? await ComponentStore.shared.install(component) }
                        }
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
                    Text("Lets you watch agents that use the computer, and take over, from the Flowcy app on your phone.")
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
