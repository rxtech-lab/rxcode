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

public struct RemoteAgentAvatar: View {
    let contact: RemoteAgentContact
    let size: CGFloat

    public init(contact: RemoteAgentContact, size: CGFloat = 36) {
        self.contact = contact
        self.size = size
    }

    public var body: some View {
        AgentManagementUI.AgentAvatarView(avatar: contact.avatar, size: size, tint: contact.tint, animated: false)
    }
}

public struct RemoteAgentEditor: View {
    let contact: RemoteAgentContact
    public init(contact: RemoteAgentContact) { self.contact = contact }

    public var body: some View {
        RuntimeProfileEditor(machine: contact.machine, original: contact.agent) { _ in }
    }
}

/// The agent tab owns navigation. Only editing and secondary actions present sheets.
public struct RemoteAgentConversation: View {
    private let contact: RemoteAgentContact
    @State private var initial: RuntimeRun?
    @State private var loaded = false
    @State private var failure: String?
    @State private var editing = false
    @State private var retry = 0

    public init(contact: RemoteAgentContact) { self.contact = contact }

    private var hasDesktopHeader: Bool {
        #if os(macOS)
            true
        #else
            false
        #endif
    }

    public var body: some View {
        Group {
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
            } else if loaded {
                RuntimeChat(machine: contact.machine, agent: contact.agent, workspace: nil, initial: initial,
                            showsMachineHeader: !hasDesktopHeader)
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(contact.name)
        .toolbar {
            if !hasDesktopHeader && contact.canEdit {
                ToolbarItem {
                    Button("Edit Agent", systemImage: "pencil") { editing = true }
                }
            }
        }
        .sheet(isPresented: $editing) { RemoteAgentEditor(contact: contact) }
        .sensoryFeedback(.selection, trigger: editing) { $1 }
        .task(id: [contact.id, contact.agent.provider.rawValue, contact.agent.model ?? "",
                   String(contact.canChat), String(retry)]) {
            let directory = RuntimeDirectory.shared
            do {
                if !contact.isConnected && retry > 0 { try await directory.refreshAgents(contact.machine) }
                guard contact.canChat else { return }
                failure = nil
                loaded = false
                let runs = try await directory.request(.runs, on: contact.machine).runs ?? []
                try Task.checkCancellation()
                initial = MachineAgents.latest(contact.agent, runs: runs)
                loaded = true
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }
}
