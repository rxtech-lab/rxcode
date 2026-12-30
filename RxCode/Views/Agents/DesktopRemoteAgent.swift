import AgentManagementUI
import RxAgentManagement
import RxCodeChatKit
import RxCodeCore
import SwiftUI

/// The same actions drive the sidebar, Team cards, and conversation header.
@MainActor
struct DesktopRemoteAgent: AgentInterface {
    let contact: RemoteAgentContact
    let select: AgentOperations.Handler
    private(set) var operations: AgentOperations
    var id: AgentKey { avatar.cacheKey }
    var avatar: any AgentAvatar { contact.desktopAvatar }
    var name: String { contact.name }
    var capacities: [AgentCapacity] { AgentCapacity.allCases.filter { operations.supports($0) } }

    init(contact: RemoteAgentContact, select: @escaping AgentOperations.Handler, edit: @escaping AgentOperations.Handler) {
        self.contact = contact
        self.select = select
        var actions = AgentOperations()
        if contact.canChat { actions.register(.chat, perform: select) }
        if contact.canEdit { actions.register(.editAgent, perform: edit) }
        operations = actions
    }
    /// Runtime actions operate on the displayed conversation, including its
    /// current turn and any approvals. Only advertise actions the host supports.
    private func withActions(_ actions: RemoteAgentChatActions?, showEmail: @escaping () -> Void) -> Self {
        guard let actions, contact.canChat else { return self }
        var agent = self
        agent.operations.register(.voiceChat, enabled: actions.canCall, perform: actions.call)
        agent.operations.register(.chat) { actions.show(.chat) }
        agent.operations.register(.activity, perform: actions.history)
        agent.operations.register(.apps) { actions.show(.apps) }
        agent.operations.register(.email, perform: showEmail)
        if let subagents = actions.subagents { agent.operations.register(.subagents, perform: subagents) }
        if let memory = actions.memory { agent.operations.register(.memory, perform: memory) }
        if let schedules = actions.schedules { agent.operations.register(.schedules, perform: schedules) }
        if let hooks = actions.hooks { agent.operations.register(.events, perform: hooks) }
        return agent
    }

    @ViewBuilder
    func header(sidebarVisible: Binding<Bool>, actions: RemoteAgentChatActions?,
                showEmail: @escaping () -> Void = {}) -> some View {
        let activity = actions?.activity ?? .idle
        DesktopAgentHeader(agent: withActions(actions, showEmail: showEmail), sidebarVisible: sidebarVisible,
                           subtitle: contact.modelLine, pose: activity.avatarPose, tint: contact.tint,
                           status: activity.avatarStatus, selection: actions?.selection ?? .chat,
                           reconnecting: !contact.isConnected,
                           additionalActions: actions.map { controls in
                               AnyView(Group {
                                   Button("New Conversation", systemImage: "square.and.pencil",
                                          action: controls.newConversation).disabled(!controls.canStart)
                               })
                           }) {
            DesktopRemoteTag()
            if contact.isConnected { AgentActivityPill(activity: activity) }
        }
        ClaudeThemeDivider()
    }

    /// Pages below the header, as for an agent on this Mac.
    @ViewBuilder
    func page(_ feature: AgentCapacity, actions: RemoteAgentChatActions) -> some View {
        if feature == .apps {
            DesktopAgentApps(owner: contact.appOwner, runtime: contact)
        } else {
            NavigationStack { actions.destination(feature) }
        }
    }
}
