import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

/// The memory of any agent on iPhone and iPad: one on a paired Mac or on a runtime.
struct MobileAgentMemoryView: View {
    let source: AgentMemorySource

    var body: some View {
        AgentMemoryView(source: source) { scopes, scope in
            MobileAgentGraphMemoryView(source: source, scopes: scopes, scope: scope)
        } settings: { EmptyView() }
        .navigationTitle("Memory")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Follows the paired Mac's connection and the notes it sends.
struct MobilePairedAgentMemory: View {
    @EnvironmentObject private var state: MobileAppState
    let profile: AgentProfile

    var body: some View {
        MobileAgentMemoryView(source: .init(agent: profile, state: state))
    }
}

extension AgentMemorySource {
    init(agent: AgentProfile, state: MobileAppState) {
        self.init(
            id: "\(state.pairedDesktopPubkey ?? "") \(state.agentHub.workspaceID ?? "") \(agent.id)", agent: agent.id,
            name: agent.displayName, tint: Color(hex: agent.colorHex), host: String(localized: "your Mac"),
            isConnected: { state.isPaired }, notes: { state.agentHub.memory(for: agent.id) },
            scopes: {
                let reply = try await state.performAgentRequest(.init(operation: .memoryListScopes, agentID: agent.id))
                return (reply.memoryScopes ?? []).map { Scope(id: $0.id, name: $0.name) }
            }
        ) { request, scope in
            guard let payload = AgentRequestPayload(memory: request, agent: agent.id, scope: scope) else {
                return AgentMemoryReply(notes: state.agentHub.memory(for: agent.id))
            }
            let reply = try await state.performAgentRequest(payload)
            return AgentMemoryReply(catalog: reply.memoryCatalog, page: reply.memoryPage, graph: reply.memoryGraph)
        }
    }
}
