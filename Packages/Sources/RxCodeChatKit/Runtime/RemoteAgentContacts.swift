import AgentManagementUI
import CryptoKit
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
    public var appOwner: String { "runtime:" + id }
    /// Flowcy's local mailbox API expects a UUID. Copies of a profile on
    /// different hosts must not acquire the original agent's inbox.
    public var mailboxID: UUID {
        var bytes = Array(SHA256.hash(data: Data(("runtime-mailbox:" + id).utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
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
    public var acceptsSharedFiles: Bool {
        canChat && machine.relay != nil && status?.allows(.agentSharedFiles) == true
            && status?.installed.contains(agent.provider) == true
    }
    public var supportsLiveBrowser: Bool { canChat && status?.allows(.agentLiveBrowser) == true }

    @MainActor public func browserFrame(for run: UUID, after revision: String?) async throws -> (revision: String?, image: Data?) {
        guard supportsLiveBrowser else { throw RuntimeFailure("Live Browser is unavailable.") }
        let reply = try await RemoteAgents.request(.agentBrowserFrame(agent: agent.id, run: run, after: revision), on: machine.id)
        return (reply.revision, reply.data)
    }

    public var canEdit: Bool { isConnected && status?.allows(.agents) == true && status?.allows(.manageAgents) == true }
    public var needsAgentAccess: Bool {
        isConnected && status?.supports(.manageAgents) == true && status?.permissions.contains(.agents) == false
    }

    @MainActor public func refreshAccess() async throws {
        try await RuntimeDirectory.shared.refreshAgents(machine)
    }

    @MainActor public var deviceLabel: String? {
        try? String(RuntimeDirectory.shared.identity(machine.id).id.prefix(16))
    }
    public var colorHex: String { agent.colorHex ?? AgentProfile.palette[0] }
    @MainActor public var tint: Color { Color(hex: colorHex) }
    @MainActor public var avatar: any AgentAvatar {
        if let synced = artworkSource() { return synced }
        let symbol = agent.symbol ?? AgentProfile.defaultSymbol
        return AgentAvatarSource(
            key: AgentKey(provider: "runtime", account: machine.id, id: agent.id.uuidString),
            revision: symbol, fallback: .symbol(symbol)
        ) { _ in nil }
    }
}

extension RuntimeDirectory {
    var contacts: [RemoteAgentContact] {
        machines.flatMap { machine -> [RemoteAgentContact] in
            let live = (agents[machine.id] ?? []).map { agent in
                RemoteAgentContact(machine: machine, agent: agent, status: statuses[machine.id],
                                   isConnected: routes[machine.id] != nil)
            }
            guard let restored = restoredAgents[machine.id] else { return live }
            let offline = restored.map {
                RemoteAgentContact(machine: machine, agent: $0, status: nil, isConnected: false)
            }
            return (live + offline).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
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
    @Environment(\.remoteProfileEditor) private var editor
    private let contact: RemoteAgentContact
    @State private var editing = false

    private let header: ((RemoteAgentChatActions?) -> AnyView)?
    private let page: ((AgentCapacity, RemoteAgentChatActions) -> AnyView)?

    public init(contact: RemoteAgentContact) {
        self.contact = contact
        self.header = nil
        self.page = nil
    }

    /// The page replaces the chat below the header. The chat keeps its draft and stays up to date.
    public init<Header: View, Page: View>(contact: RemoteAgentContact,
                              @ViewBuilder header: @escaping (RemoteAgentChatActions?) -> Header,
                              @ViewBuilder page: @escaping (AgentCapacity, RemoteAgentChatActions) -> Page) {
        self.contact = contact
        self.header = { AnyView(header($0)) }
        self.page = { AnyView(page($0, $1)) }
    }

    public var body: some View {
        RuntimeChat(machine: contact.machine, agent: contact.agent, workspace: nil, initial: nil,
                    agentHeader: header, agentPage: page, directoryContact: contact)
        .id(contact.id)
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
    }
}

#if os(iOS)
public extension RemoteAgentContact {
    /// Shares start an independent personal conversation. Never attach external
    /// content to the most recent task or inherit a task's permission override.
    @MainActor func receiveShare(_ text: String, id requestID: UUID, files: [RuntimeFileShare.File]) async throws {
        guard let current = RemoteAgents.contacts.first(where: { $0.id == id }), current.canChat,
              current.status?.installed.contains(current.agent.provider) == true,
              !files.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RuntimeFailure("Reconnect to the runtime and check chat access.")
        }
        var submission: RuntimeSubmission
        let command: RuntimeCommand
        if files.isEmpty {
            submission = RuntimeSubmission(id: requestID, agent: current.agent.id,
                provider: current.agent.provider, model: current.agent.model, prompt: text)
            if current.status?.allows(.agentTools) == true { submission.agentTools = true }
            command = .submit(submission)
        } else {
            guard current.acceptsSharedFiles else { throw RuntimeFailure("Check runtime attachment access.") }
            var share = RuntimeFileShare(id: requestID, agent: current.agent, caption: text, files: files)
            if current.status?.allows(.agentTools) == true { share.agentTools = true }
            submission = try share.submission()
            command = .shareAgentFiles(share)
        }
        let reply = try await RuntimeDirectory.shared.request(command, on: current.machine, scope: .agentChat)
        guard reply.runs?.first?.submission == submission else { throw URLError(.badServerResponse) }
    }
}
#endif
