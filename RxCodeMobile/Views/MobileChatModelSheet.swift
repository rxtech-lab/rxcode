import RuntimeProtocol
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

private extension MobileChatModel {
    var key: String { AgentModel.key(for: model, provider: provider) }

    func section(in settings: MobileSettingsSnapshot?) -> AgentModelSection? {
        settings?.pickerSections.first { section in
            section.models.contains { $0.provider == provider && $0.id == model }
        }
    }

    func title(in settings: MobileSettingsSnapshot?) -> String {
        if let label = section(in: settings)?.models.first(where: { $0.id == model })?.displayName { return label }
        if provider == .remote, let selection = RemoteAgentSelection(model) {
            return selection.model ?? String(localized: "\(selection.client.name) Default")
        }
        return model
    }
}

struct MobileChatModelButton: View {
    @EnvironmentObject private var state: MobileAppState
    let summary: SessionSummary
    @State private var showingSheet = false

    var body: some View {
        let settings = state.desktopSettings
        Button {
            MobileHaptics.buttonTap()
            showingSheet = true
        } label: {
            HStack(spacing: 6) {
                if let choice = summary.chatModel {
                    Text(choice.title(in: settings)).truncationMode(.middle)
                    let levels = settings?.reasoningLevels(for: choice.provider, model: choice.model) ?? []
                    if !levels.isEmpty {
                        let index = levels.firstIndex { $0.id == (choice.effort ?? settings?.selectedEffort) }
                        Text(index.map { levels[$0].displayName } ?? String(localized: "Default"))
                            .foregroundStyle(Color.thinkingAccent(index: index, count: levels.count))
                            .layoutPriority(1)
                    }
                } else {
                    Label("Model Usage", systemImage: "chart.bar")
                }
                Image(systemName: "chevron.up").font(.caption2).foregroundStyle(.secondary)
            }
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .padding(.horizontal, 14)
            .frame(minHeight: 34)
            .glassEffect(.regular.interactive(), in: .capsule)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("chat-model-controls")
        .sheet(isPresented: $showingSheet) {
            MobileChatModelSheet(summary: summary)
                .mobileSheetPresentation([.large])
        }
    }
}

private struct MobileChatModelSheet: View {
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.dismiss) private var dismiss
    let summary: SessionSummary
    @State private var selection: MobileChatModel?
    @State private var picker: MobileModelPickerSnapshot?
    @State private var discovered: [String: [ReasoningLevel]] = [:]
    @State private var loading = false
    @State private var saving = false
    @State private var error: String?

    init(summary: SessionSummary) {
        self.summary = summary
        _selection = State(initialValue: summary.chatModel)
    }

    private var settings: MobileSettingsSnapshot? { state.desktopSettings }

    private func levels(for model: MobileChatModel) -> [ReasoningLevel] {
        discovered[model.key] ?? settings?.reasoningLevels(for: model.provider, model: model.model) ?? []
    }

    var body: some View {
        NavigationStack {
            Form {
                if let choice = selection {
                    Section {
                        modelButton(choice)
                        if !levels(for: choice).isEmpty {
                            MobileThinkingControl(levels: levels(for: choice), selection: Binding(
                                get: { selection?.effort }, set: { selection?.effort = $0 }
                            ), settingsEffort: settings?.selectedEffort)
                            .id(choice.key)
                        } else if loading {
                            ProgressView("Checking thinking levels…")
                        }
                    } footer: {
                        if summary.isStreaming {
                            Text("You can change models when this turn finishes.")
                        }
                    }
                    .disabled(summary.isStreaming)
                } else {
                    Text("Update RxCode on your Mac to change this chat’s model.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                MobileModelUsage()
            }
            .navigationTitle("Model & Usage")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                if selection != nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { Task { await save() } }
                            .disabled(summary.isStreaming || selection == summary.chatModel)
                            .accessibilityIdentifier("chat-model-done")
                    }
                }
            }
            .disabled(saving)
            .overlay {
                if saving {
                    ProgressView("Updating model…")
                        .padding().background(.regularMaterial, in: .rect(cornerRadius: 16))
                }
            }
            .sheet(item: $picker) { snapshot in
                MobileModelPicker(snapshot: snapshot, sections: settings?.pickerSections ?? []) { model in
                    var next = MobileChatModel(provider: model.provider, model: model.id)
                    guard next.key != selection?.key else { return }
                    next.effort = levels(for: next).first { $0.id == selection?.effort }?.id
                    selection = next
                }
                .mobileSheetPresentation([.large])
                .task { await state.requestSnapshot(reason: "chat_model_picker") }
            }
            .task(id: selection?.key) { await discoverLevels() }
            .alert("Could Not Update Model", isPresented: Binding(
                get: { error != nil }, set: { if !$0 { error = nil } }
            )) { Button("OK", role: .cancel) {} } message: { Text(error ?? "") }
        }
    }

    private func modelButton(_ choice: MobileChatModel) -> some View {
        Button {
            MobileHaptics.buttonTap()
            picker = MobileModelPickerSnapshot(selectedProvider: choice.provider, selectedModelID: choice.model)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "cpu").font(.title2)
                    .foregroundStyle(.indigo)
                    .frame(width: 42, height: 42)
                    .background(.indigo.opacity(0.12), in: .rect(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 3) {
                    Text(choice.title(in: settings)).font(.headline).foregroundStyle(.primary)
                    Text(choice.section(in: settings)?.title ?? choice.provider.displayNameText)
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.up.chevron.down").font(.footnote.bold()).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("chat-choose-model")
    }

    private func discoverLevels() async {
        loading = false
        guard let choice = selection, levels(for: choice).isEmpty, discovered[choice.key] == nil else { return }
        loading = true
        defer { if !Task.isCancelled { loading = false } }
        let request = MobileChatModelRequest(sessionID: summary.id, selection: choice)
        if let result = try? await state.autopilotSend(.project, .chatReasoningLevels, body: request,
                                                       as: [ReasoningLevel].self), !Task.isCancelled {
            discovered[choice.key] = result
        }
    }

    private func save() async {
        guard !saving, let selection else { return }
        saving = true
        defer { saving = false }
        do {
            let request = MobileChatModelRequest(sessionID: summary.id, selection: selection)
            let updated = try await state.autopilotSend(.project, .updateChatModel, body: request, as: SessionSummary.self)
            state.upsertSessionSummary(updated)
            MobileHaptics.connected()
            dismiss()
        } catch {
            MobileHaptics.connectionError()
            self.error = error.localizedDescription
        }
    }
}
