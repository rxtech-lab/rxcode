import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

extension RemoteAgentContact {
    @MainActor var mobileEditor: some View {
        mobileEditor(showModels: false)
    }

    @MainActor func mobileEditor(showModels: Bool) -> some View {
        MobileAgentEditorSheet(
            draft: .init(profile: profile, isNew: false),
            runtime: AgentRuntimeSelection(editing: self), showModels: showModels
        ) { _ in }
        .mobileSheetPresentation([.large])
    }
}

struct MobileAgentEditorDraft: Identifiable {
    var profile: AgentProfile
    let isNew: Bool
    var id: UUID { profile.id }
}

/// Create on the selected runtime, or edit an existing profile on its original host.
struct MobileAgentEditorSheet: View {
    enum SavedAgent {
        case mac(UUID)
        case remote(String)
    }

    @EnvironmentObject private var state: MobileAppState
    @Environment(FlowcyAgentState.self) private var cloud
    @Environment(\.dismiss) private var dismiss
    let isNew: Bool
    let showModels: Bool
    let embedded: Bool
    let onSaved: (SavedAgent) -> Void
    @State private var profile: AgentProfile
    @State private var runtime: AgentRuntimeSelection
    /// Keep an existing custom Mac look available while previewing other appearances.
    private let originalPetLookId: String?
    @State private var studioDraft: MobileAvatarDraft?
    @State private var showingRuntimeStudio = false
    @State private var email: String?
    @State private var action = FlowcyCloudAction()
    @State private var confirmsDelete = false

    init(draft: MobileAgentEditorDraft, runtime: AgentRuntimeSelection? = nil, showModels: Bool = false,
         embedded: Bool = false, onSaved: @escaping (SavedAgent) -> Void) {
        isNew = draft.isNew
        self.showModels = showModels
        self.embedded = embedded
        self.onSaved = onSaved
        _profile = State(initialValue: draft.profile)
        _runtime = State(initialValue: runtime ?? AgentRuntimeSelection())
        originalPetLookId = draft.profile.petLookId
    }

    private var modelSections: [AgentModelSection] { state.desktopSettings?.pickerSections ?? [] }
    private var supportsProfile: Bool { !runtime.isRemote || runtime.supportsProfile }
    private var canSave: Bool {
        guard action.status == nil, !profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return runtime.isRemote ? runtime.canSave : state.isPaired
    }

    private var avatar: MobileAgentAvatar {
        if runtime.isRemote {
            return MobileAgentAvatar(preset: profile, remote: runtime.editedContact, draft: studioDraft, size: 76)
        }
        var avatar = MobileAgentAvatar(profile: profile, agent: state.agentHub.agent(id: profile.id), state: state, size: 76)
        if let studioDraft, studioDraft.id == profile.petLookId { avatar.sprite = studioDraft.sprite }
        return avatar
    }

    var body: some View {
        AgentPageNavigation(embedded: embedded) {
            editorForm
        }
        .interactiveDismissDisabled(embedded || action.status != nil)
        .flowcyCloudFeedback(action)
    }

    private var editorForm: some View {
        Form {
            if isNew || runtime.isEditing {
                AgentRuntimePicker(selection: runtime, localName: state.isPaired ? state.pairedDesktopName : nil)
            }
            if showModels {
                models
            } else if runtime.isRemote || state.isPaired {
                MobileAgentIdentitySection(name: $profile.name, email: email) {
                    avatar
                }
                if supportsProfile { appearance }
                models
                behavior
                if !runtime.isRemote { macCapabilities }
            }
            if !showModels && runtime.canDelete {
                Section {
                    Button("Delete Agent…", role: .destructive) {
                        MobileHaptics.buttonTap()
                        confirmsDelete = true
                    }
                    .confirmationDialog("Delete \(profile.displayName)?", isPresented: $confirmsDelete,
                                        titleVisibility: .visible) {
                        Button("Delete Agent", role: .destructive) {
                            action.run("Deleting agent…") {
                                try await runtime.delete()
                                dismiss()
                            }
                        }
                    } message: {
                        Text("This removes the profile, schedules and events. Files and conversation history remain on Linux.")
                    }
                }
            }
        }
        .onChange(of: runtime.machineID) {
            if let studioDraft, profile.petLookId == studioDraft.id { profile.petLookId = nil }
            studioDraft = nil
        }
        .task(id: runtime.isRemote) {
            guard !runtime.isRemote, state.isPaired else { return }
            await state.requestSnapshot(reason: "agent_model_picker")
        }
        .task(id: cloud.activeAccountID) {
            email = nil
            guard !showModels, !isNew, let api = cloud.cloudTransport as? CloudAgentClient else { return }
            let info = try? await api.localMailbox(agentID: runtime.mailboxID(for: profile.id))
            if !Task.isCancelled { email = info?.mailbox?.address }
        }
        .navigationTitle(showModels ? "Agent Model" : (isNew ? "New Agent" : "Edit Agent"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !embedded {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save() }
                    .disabled(!canSave)
                    .accessibilityIdentifier("agent-editor-save")
            }
        }
    }

    private var appearance: some View {
        Section {
            if runtime.isRemote {
                Button("Avatar Studio", systemImage: "person.crop.square") {
                    MobileHaptics.buttonTap()
                    showingRuntimeStudio = true
                }
                .accessibilityIdentifier("agent-avatar-studio")
                .sheet(isPresented: $showingRuntimeStudio) {
                    MobileAgentAvatarPicker(profile: profile, contact: runtime.editedContact,
                                              sharesArtwork: runtime.sharesArtwork, draft: studioDraft) { look, draft in
                        studioDraft = draft
                        profile.petLookId = look
                    }
                }
            } else {
                MobileAvatarStudioButton(target: .local(profile, avatar) { draft in
                    studioDraft = draft
                    profile.petLookId = draft.id
                })
            }
            Picker("Avatar", selection: $profile.petLookId) {
                Text("Symbol").tag(nil as String?)
                ForEach(MobilePetPreset.allCases, id: \.self) { pet in
                    Text(pet.name).tag(Optional(pet.rawValue))
                }
                if let originalPetLookId, MobilePetPreset(rawValue: originalPetLookId) == nil {
                    Text("Custom Pet").tag(Optional(originalPetLookId))
                }
                if let studioDraft {
                    Text("Studio Draft").tag(Optional(studioDraft.id))
                }
            }
            .pickerStyle(.navigationLink)
            .accessibilityIdentifier("agent-avatar-picker")
            .onChange(of: profile.petLookId) { _, _ in MobileHaptics.buttonTap() }
            if profile.petLookId == nil {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 40), spacing: 8)], spacing: 8) {
                    ForEach(AgentProfile.symbols, id: \.self) { symbol in
                        Button {
                            MobileHaptics.buttonTap()
                            profile.symbol = symbol
                        } label: {
                            Image(systemName: symbol)
                                .font(.system(size: 16))
                                .frame(width: 40, height: 40)
                                .background(
                                    RoundedRectangle(cornerRadius: 10).fill(
                                        profile.symbol == symbol
                                            ? Color(hex: profile.colorHex).opacity(0.22)
                                            : Color(.tertiarySystemFill)
                                    )
                                )
                                .foregroundStyle(profile.symbol == symbol ? Color(hex: profile.colorHex) : .primary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(symbol)
                        .accessibilityAddTraits(profile.symbol == symbol ? .isSelected : [])
                    }
                }
                .padding(.vertical, 4)
            }
            HStack {
                ForEach(AgentProfile.palette, id: \.self) { hex in
                    Button {
                        MobileHaptics.buttonTap()
                        profile.colorHex = hex
                    } label: {
                        Circle()
                            .fill(Color(hex: hex))
                            .frame(width: 28, height: 28)
                            .overlay {
                                if profile.colorHex == hex {
                                    Image(systemName: "checkmark")
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(.white)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel(hex)
                    .accessibilityAddTraits(profile.colorHex == hex ? .isSelected : [])
                }
            }
        } header: {
            Text("Appearance")
        } footer: {
            if runtime.isRemote && !runtime.sharesAvatar {
                Text("This runtime saves the avatar choice on this device only.")
            } else if runtime.isRemote && !runtime.sharesArtwork, let look = profile.petLookId, MobilePetPreset(rawValue: look) == nil {
                Text("This custom avatar appears on the Mac where it was created. This device shows its symbol.")
            }
        }
    }

    private var models: some View {
        Section {
            if runtime.isRemote {
                RuntimeAgentModelPicker(selection: runtime, sections: modelSections)
            } else {
                AgentProfileModelPickers(profile: $profile, sections: modelSections)
                AgentFallbackSettings(profile: $profile, sections: modelSections)
            }
        } header: {
            Text("Models")
        } footer: {
            if !runtime.isRemote {
                Text("Workspace Default follows Settings → Tasks on your Mac. Follow Agent uses the current conversation model. Changes apply only to new subagents.")
            }
        }
    }

    @ViewBuilder
    private var behavior: some View {
        Section {
            if supportsProfile {
                Picker("Tone", selection: $profile.tone) {
                    ForEach(AgentTone.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                .sensoryFeedback(.selection, trigger: profile.tone)
            }
            TextField("Role and standing instructions", text: $profile.instructions,
                      prompt: Text("What this agent is for and how it should work"), axis: .vertical)
                .lineLimit(3...8)
            if supportsProfile {
                TextField("Personality", text: $profile.personality,
                          prompt: Text("How it talks and behaves"), axis: .vertical)
                    .lineLimit(2...6)
            }
        } header: {
            Text("Behavior")
        } footer: {
            if !runtime.isRemote {
                Text("The first line of the instructions tells teammates what this agent is good at, so they know when to ask it for help.")
            }
        }
        if runtime.isRemote && supportsProfile {
            @Bindable var selection = runtime
            Section {
                TextField("Facts and preferences", text: $selection.memory, axis: .vertical).lineLimit(3...10)
            } header: {
                Text("Memory")
            } footer: {
                Text("Shared with this agent on every run. Keep credentials out of these notes.")
            }
        }
    }

    @ViewBuilder
    private var macCapabilities: some View {
        Section {
            Picker("Voice mode", selection: $profile.voiceMode) {
                ForEach(AgentVoiceMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            .accessibilityIdentifier("agent-voice-mode")
            .onChange(of: profile.voiceMode) { _, _ in MobileHaptics.buttonTap() }
        } header: {
            Text("Voice Calls")
        } footer: {
            if profile.voiceMode == .codexRealtime {
                Text("Talk directly with Codex using live audio.")
            } else {
                Text("Your Mac transcribes your speech, sends it to this agent’s chat model, and reads its reply aloud.")
            }
        }

        Section("Capabilities") {
            Toggle("Notify This Phone", isOn: $profile.notifiesPhone)
            Toggle("Call This Phone", isOn: $profile.callsPhone)
                .accessibilityIdentifier("agent-calls-phone")
                .onChange(of: profile.callsPhone) { _, _ in MobileHaptics.buttonTap() }
            Toggle("Allow Computer Use", isOn: $profile.computerUse.isEnabled)
            if profile.computerUse.isEnabled {
                Picker("Computer Use", selection: $profile.computerUse.mode) {
                    ForEach(AgentComputerUseMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
            }
        }
    }

    private func save() {
        guard canSave else { return }
        action.run("Saving…") {
            if showModels && runtime.isRemote {
                let contact = try await runtime.saveModel()
                onSaved(.remote(contact.id))
                dismiss()
                return
            }
            var payload = profile
            payload.name = payload.name.trimmingCharacters(in: .whitespacesAndNewlines)
            payload.updatedAt = .now
            if runtime.isRemote {
                let artwork = studioDraft?.id == payload.petLookId ? studioDraft?.png : nil
                let contact = try await runtime.save(payload, artwork: artwork)
                onSaved(.remote(contact.id))
            } else {
                let result = try await state.performAgentRequest(
                    .init(operation: isNew ? .createAgent : .updateAgent, agent: payload, agentID: payload.id)
                )
                onSaved(.mac(result.agentID ?? payload.id))
            }
            dismiss()
        }
    }
}

struct MobileAgentIdentitySection<Avatar: View>: View {
    @Binding var name: String
    let email: String?
    @ViewBuilder let avatar: () -> Avatar

    var body: some View {
        Section {
            VStack(spacing: 10) {
                avatar()
                TextField("Name", text: $name, prompt: Text("Researcher, Planner, Inbox Helper…"))
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("agent-editor-name")
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            AgentProfileEmail(address: email)
        }
    }
}
