import RxCodeChatKit
import RxCodeCore
import SwiftUI

/// Chooses the model for a repair, starting from the project's default.
struct RepairModelPicker: View {
    let project: Project?
    @Binding var selection: AgentModel?
    @Environment(AppState.self) private var appState

    var body: some View {
        let sections = appState.codingModelSections.filter { $0.provider != .flowcy || appState.isSignedIn }
        let models = sections.flatMap(\.models)
        let preferred = appState.defaultModelSelection(for: project)
        let resolved = models.first { $0.key == selection?.key }
            ?? models.first { $0.provider == preferred.provider && $0.id == preferred.model }
            ?? models.first
        Picker("Model", selection: Binding(
            get: { resolved?.key },
            set: { key in selection = models.first { $0.key == key } }
        )) {
            ForEach(sections, id: \.id) { section in
                Section(section.title) {
                    ForEach(section.models, id: \.key) { option in
                        Text(option.displayName).tag(Optional(option.key))
                    }
                }
            }
        }
        .pickerStyle(.menu)
        .menuOrder(.fixed)
        .onChange(of: resolved?.key, initial: true) { selection = resolved }
    }
}

/// The agent's chat while it works on a repair.
struct RepairConversation: View {
    let window: WindowState
    let bridge: ChatBridge
    let latestToolIdentifier: String

    var body: some View {
        ChatView(showsStatusLine: false, inputAccessory: {
            Label(bridge.modelDisplayName, systemImage: "cpu")
                .lineLimit(1)
                .foregroundStyle(.secondary)
            if let mode = window.sessionPermissionMode {
                Label(mode.displayNameText, systemImage: mode.systemImage)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }, aboveInputAccessory: {
            VStack(alignment: .leading, spacing: 6) {
                RepairToolSummary(bridge: bridge, identifier: latestToolIdentifier)
                AgentConfirmationBanner()
                PermissionQueueBanner()
            }
        })
        .environment(\.showsTranscriptMessageSlider, false)
        .repairPrompts(window: window, bridge: bridge)
    }
}

struct RepairToolSummary: View {
    let bridge: ChatBridge
    let identifier: String

    var body: some View {
        if bridge.isStreaming, let latest = bridge.messages.reversed().lazy.compactMap({ $0.toolCalls.last }).first {
            ChatTransientToolSummaryView(tools: [latest], isStreaming: bridge.isStreaming)
                .padding(.horizontal, 16)
                .accessibilityIdentifier(identifier)
        }
    }
}

extension View {
    /// Shows the agent's questions, approvals and confirmations over this view.
    func repairPrompts(window: WindowState, bridge: ChatBridge) -> some View {
        modifier(ChatDetailModifiers())
            .agentPromptUI(scopedToSession: true)
            .environment(window)
            .environment(bridge)
    }
}
