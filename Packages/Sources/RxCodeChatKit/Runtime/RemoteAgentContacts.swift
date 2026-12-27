import AgentManagementUI
import RxAgentManagement
import RuntimeProtocol
import RxCodeCore
import SwiftUI

/// The same profile can be copied to several hosts, including from this Mac.
public nonisolated struct RemoteAgentContact: Identifiable, Sendable {
    let machine: ExecutionMachine
    let agent: RuntimeAgent
    let status: RuntimeStatus?
    public let isConnected: Bool

    public var id: String { machine.id + ":" + agent.id.uuidString }
    public var name: String { agent.name }
    public var machineName: String { machine.name }
    public var subtitle: String {
        let detail = isConnected ? agent.provider.name : String(localized: "Offline", bundle: .module)
        return "\(machineName) · \(detail)"
    }
    @MainActor public var modelLine: String { "\(machineName) · \(modelLabel)" }
    @MainActor public var modelLabel: String {
        let client = status?.clients?.first { $0.id == agent.provider }?.name ?? agent.provider.name
        let model = agent.model.flatMap { id in
            status?.catalog(agent.provider)?.models.first { $0.id == id }?.shortName ?? id
        }
        return [model ?? client, agent.tone.flatMap(AgentTone.init(rawValue:))?.displayNameText]
            .compactMap(\.self).joined(separator: " · ")
    }
    public var canChat: Bool { isConnected && status?.allows(.conversations) == true }
    public var canEdit: Bool { isConnected && status?.allows(.manageAgents) == true }
    public var colorHex: String { agent.colorHex ?? AgentProfile.palette[0] }
    @MainActor public var tint: Color { Color(hex: colorHex) }
    @MainActor public var avatar: any AgentAvatar {
        let symbol = agent.symbol ?? AgentProfile.defaultSymbol
        return AgentAvatarSource(
            key: AgentKey(provider: "runtime", account: machine.id, id: agent.id.uuidString),
            revision: symbol, fallback: .symbol(symbol)
        ) { _ in nil }
    }
}

extension RuntimeDirectory {
    var contacts: [RemoteAgentContact] {
        machines.flatMap { machine in
            (agents[machine.id] ?? []).map { agent in
                RemoteAgentContact(machine: machine, agent: agent, status: statuses[machine.id],
                                   isConnected: routes[machine.id] != nil)
            }
        }
    }
}

extension RemoteAgents {
    public static var contacts: [RemoteAgentContact] { RuntimeDirectory.shared.contacts }

    public static func refreshContacts() async {
        await withTaskGroup(of: Void.self) { group in
            for machine in RuntimeDirectory.shared.machines {
                group.addTask { try? await RuntimeDirectory.shared.refreshAgents(machine) }
            }
        }
    }
}

private struct RuntimeAgentUpdates: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        let ids = scenePhase == .active ? RuntimeDirectory.shared.machines.map(\.id) : []
        content.task(id: ids) {
            guard !ids.isEmpty else { return }
            while !Task.isCancelled {
                await RemoteAgents.refreshContacts()
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }
}

extension View {
    public func runtimeAgentUpdates() -> some View { modifier(RuntimeAgentUpdates()) }
}

extension EnvironmentValues {
    @Entry var remoteProfileEditor: (@MainActor (RemoteAgentContact) -> AnyView)?
    @Entry var remoteAvatarSource: (@MainActor (RemoteAgentContact) -> any AgentAvatar)?
}

extension View {
    public func remoteAgentEditor<Editor: View>(
        @ViewBuilder _ editor: @escaping @MainActor (RemoteAgentContact) -> Editor
    ) -> some View {
        environment(\.remoteProfileEditor, { AnyView(editor($0)) })
    }

    public func remoteAgentAvatar(_ source: @escaping @MainActor (RemoteAgentContact) -> any AgentAvatar) -> some View {
        environment(\.remoteAvatarSource, source)
    }
}

public struct RemoteAgentAvatar: View {
    @Environment(\.remoteAvatarSource) private var source
    let contact: RemoteAgentContact
    let size: CGFloat
    let activity: AgentActivity

    public init(contact: RemoteAgentContact, size: CGFloat = 36, activity: AgentActivity = .idle) {
        self.activity = activity
        self.contact = contact
        self.size = size
    }

    public var body: some View {
        AgentManagementUI.AgentAvatarView(avatar: source?(contact) ?? contact.avatar,
            activity: AvatarPose(rawValue: activity.rawValue) ?? .idle, size: size, tint: contact.tint)
    }
}

/// The agent tab owns navigation. Only editing and secondary actions present sheets.
public struct RemoteAgentConversation: View {
    #if os(iOS)
    @Environment(\.runtimeAgentChat) private var chat
    #endif
    @Environment(\.remoteProfileEditor) private var editor
    private let contact: RemoteAgentContact
    @State private var initial: RuntimeRun?
    @State private var loadedConversation: String?
    @State private var failure: String?
    @State private var editing = false
    @State private var retry = 0

    private let header: ((RemoteAgentChatActions?) -> AnyView)?

    public init(contact: RemoteAgentContact) {
        self.contact = contact
        self.header = nil
    }

    public init<Header: View>(contact: RemoteAgentContact,
                              @ViewBuilder header: @escaping (RemoteAgentChatActions?) -> Header) {
        self.contact = contact
        self.header = { AnyView(header($0)) }
    }

    private var conversationID: String {
        RemoteAgentSelection(machineID: contact.machineID, client: contact.agent.provider,
                             model: contact.agent.model).id + ":" + contact.id
    }

    @ViewBuilder private var placeholder: some View {
        if !contact.isConnected || failure != nil {
            ContentUnavailableView {
                Label("Unable to connect", systemImage: "network.slash")
            } description: {
                Text(failure ?? contact.machineName)
            } actions: {
                Button("Retry") { retry += 1 }.buttonStyle(.borderedProminent)
            }
        } else if !contact.canChat {
            ContentUnavailableView("Chat unavailable", systemImage: "lock",
                description: Text("This device needs access to run conversations on \(contact.machineName)."))
        } else {
            ProgressView()
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            if loadedConversation == conversationID && contact.status?.allows(.conversations) == true {
                RuntimeChat(machine: contact.machine, agent: contact.agent, workspace: nil, initial: initial,
                            agentHeader: header)
            } else {
                header?(nil)
                let content = placeholder.frame(maxWidth: .infinity, maxHeight: .infinity)
                #if os(iOS)
                if let chat {
                    chat(contact, .placeholder(AnyView(content), isLoading: contact.canChat && failure == nil))
                } else {
                    content
                }
                #else
                content
                #endif
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(macOS)
        .navigationTitle(contact.name)
        .toolbar {
            if header == nil && contact.canEdit && editor != nil {
                ToolbarItem {
                    Button("Edit Agent", systemImage: "pencil") { editing = true }
                }
            }
        }
        .sheet(isPresented: $editing) { editor?(contact) }
        .sensoryFeedback(.selection, trigger: editing) { $1 }
        #endif
        .task(id: [conversationID, String(contact.canChat), String(retry)]) {
            let directory = RuntimeDirectory.shared
            do {
                if !contact.isConnected && retry > 0 { try await directory.refreshAgents(contact.machine) }
                guard contact.canChat, loadedConversation != conversationID else { return }
                failure = nil
                let runs = try await directory.request(.runs, on: contact.machine).runs ?? []
                try Task.checkCancellation()
                initial = MachineAgents.latest(contact.agent, runs: runs)
                loadedConversation = conversationID
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }
}
