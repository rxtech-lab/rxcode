import RxCodeChatKit
import RxCodeCore
import SwiftUI

/// The memory of any agent on the Mac: one that runs here or on a paired runtime.
struct DesktopAgentMemoryView<Settings: View>: View {
    let source: AgentMemorySource
    @ViewBuilder let settings: () -> Settings

    var body: some View {
        AgentMemoryView(source: source) { _, _ in
            AgentGraphMemoryView(source: source)
        } settings: { settings() }
    }
}

extension DesktopAgentMemoryView where Settings == EmptyView {
    init(source: AgentMemorySource) { self.init(source: source) { EmptyView() } }
}

extension AgentMemorySource {
    init(agent: AgentProfile, state: AppState) {
        self.init(
            id: "\(state.activeWorkspace.id):\(agent.id)", agent: agent.id, name: agent.displayName,
            tint: Color(hex: agent.colorHex), notes: { state.agentMemory(agent.id) }
        ) { request, scope in
            try await state.answerAgentMemory(request, agent: agent.id, scope: scope)
        }
    }
}
