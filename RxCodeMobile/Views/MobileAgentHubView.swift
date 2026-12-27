import AgentManagementUI
import RxAgentManagement
import Combine
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

/// The Agents directory is the root for Mac, remote runtime, and cloud conversations.
struct MobileAssistantView: View {
    static let selectionKey = "flowcy.assistant.selection"

    private struct SavedChat: Codable {
        enum Route: Codable {
            case cloud(String)
            case cloudAgent(String)
            case earlier(UUID)
            case remote(String)
        }

        let accountID: String
        let route: Route

        var encoded: String? {
            (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) }
        }
    }

    static func cloudAgentSelection(id: String, accountID: String?) -> String {
        guard let accountID else { return "" }
        return SavedChat(accountID: accountID, route: .cloudAgent(id)).encoded ?? ""
    }

    @EnvironmentObject private var state: MobileAppState
    @Environment(FlowcyAgentState.self) private var cloud
    @State private var destination: FlowcyAgentView.Destination?
    @State private var didLoadCloudDirectory = false
    @AppStorage(Self.selectionKey) private var selection = ""
    var onPair: () -> Void
    var onOpenRemote: () -> Void
    @State private var editing: MobileAgentEditorDraft?
    @State private var createdAgent: MobileAgentEditorSheet.SavedAgent?
    @State private var deleting: AgentHubAgent?
    @State private var status: String?
    @State private var error: String?
    @State private var showingAgentActions = false
    @State private var showingPairedComputers = false
    /// Runs after the paired-computers sheet finishes dismissing, so the next
    /// presentation (paired workspace or pairing) isn't presented on top of it.
    @State private var afterComputerPickerDismiss: (() -> Void)?
    /// Picked in the actions sheet; delivered once the sheet finishes dismissing.
    @State private var pendingAgentAction: MobileAgentAction?
    /// Delivered to the conversation view, which performs it.
    @State private var agentAction: MobileAgentAction?

    private var selectedAgent: AgentHubAgent? {
        guard state.isPaired, let id = UUID(uuidString: selection) else { return nil }
        return state.agentHub.agent(id: id)
    }

    private var savedChat: SavedChat? {
        guard selection.hasPrefix("{") else { return nil }
        return try? JSONDecoder().decode(SavedChat.self, from: Data(selection.utf8))
    }

    private var restorableChat: FlowcyAgentView.Destination? {
        guard let savedChat, savedChat.accountID == cloud.activeAccountID else { return nil }
        switch savedChat.route {
        case .cloudAgent(let id):
            guard didLoadCloudDirectory, let contact = cloud.cloudContacts.first(where: { $0.id == id }) else { return nil }
            return cloud.directConversation(for: contact).map(FlowcyAgentView.Destination.conversation)
        case .cloud(let id):
            guard didLoadCloudDirectory else { return nil }
            return (cloud.cloudGroups.first { $0.id == id } ?? cloud.cloudDirectConversations.first { $0.id == id })
                .map(FlowcyAgentView.Destination.conversation)
        case .earlier(let id):
            return cloud.earlierChat(id: id).map { _ in .earlier(id) }
        case .remote(let id):
            return RemoteAgents.contacts.contains { $0.id == id } ? .remote(id) : nil
        }
    }

    private var chatPresentation: Binding<FlowcyAgentView.Destination?> {
        Binding(get: { destination }, set: { chat in
            destination = chat
            if chat == nil, savedChat?.accountID == cloud.activeAccountID { selection = "" }
        })
    }

    private var directory: some View {
        FlowcyAgentView(
            macAgents: state.isPaired ? state.agentHub.agents.map { .init(agent: $0, state: state) } : [],
            remoteAgents: RemoteAgents.contacts,
            desktopName: state.isPaired ? state.pairedDesktopName : nil,
            onSelectMac: { selection = $0.uuidString },
            onNewAgent: newAgent,
            onOpen: open
        )
    }

    var body: some View {
        let selectedAgent = selectedAgent
        Group {
            if let agent = selectedAgent {
                MobileAgentConversationView(
                    agent: agent,
                    action: $agentAction,
                    onEdit: { editing = MobileAgentEditorDraft(profile: agent.profile, isNew: false) },
                    onDelete: { deleting = agent }
                )
                .id(agent.id)
                .id(state.pairedDesktopPubkey)
            } else {
                directory
                    .toolbar { FlowcyRemoteToolbar() }
            }
        }
        .runtimeAgentUpdates()
        .toolbar {
            if let selectedAgent {
                ToolbarItem(placement: .topBarTrailing) {
                    RuntimeDestinationPicker(agent: selectedAgent.profile, config: selectedAgent.profile.agent)
                }
                ToolbarItem(placement: .topBarLeading) {
                    MobileAgentBackButton { selection = "" }
                }
                ToolbarItem(placement: .topBarLeading) {
                    MobileAssistantPicker(item: .init(agent: selectedAgent, state: state)) {
                        showingAgentActions = true
                    }
                    .equatable()
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .navigationDestination(item: chatPresentation) { chat in
            switch chat {
            case .conversation(let conversation):
                FlowcyCloudChatView(conversation: conversation).id(conversation.id)
            case .remote(let id):
                if let contact = RemoteAgents.contacts.first(where: { $0.id == id }) {
                    RemoteAgentConversation(contact: contact).id(id)
                }
            case .earlier(let id):
                if let conversation = cloud.earlierChat(id: id) {
                    FlowcyEarlierChatView(conversation: conversation) { next in
                        guard destination == .earlier(id) else { return }
                        remember(next.map(FlowcyAgentView.Destination.conversation) ?? .earlier(id))
                    }
                    .id(id)
                }
            }
        }
        .onChange(of: restorableChat, initial: true) { _, chat in
            if destination == nil { destination = chat }
        }
        .onChange(of: RemoteAgents.contacts.map(\.id)) { _, ids in
            if case .remote(let id) = destination, !ids.contains(id) { chatPresentation.wrappedValue = nil }
        }
        .task(id: cloud.activeAccountID) {
            await cloud.loadCloudDirectory()
            if !Task.isCancelled { didLoadCloudDirectory = true }
        }
        .onChange(of: selection) { previous, current in
            if UUID(uuidString: current) != nil { destination = nil }
            if case .cloudAgent = savedChat?.route { destination = restorableChat }
            if UUID(uuidString: previous) != nil || UUID(uuidString: current) != nil {
                MobileHaptics.buttonTap()
            }
        }
        .task(id: state.pairedDesktopPubkey) {
            if state.isPaired { try? await state.sendAgentPayload(.agentRequest(.init(operation: .refresh))) }
        }
        // Presented from here, not from the conversation's toolbar: every
        // streamed message re-renders the conversation and its toolbar, which
        // kept rebuilding a toolbar menu so it couldn't be scrolled.
        .sheet(isPresented: $showingAgentActions, onDismiss: {
            if pendingAgentAction == .pairedComputers {
                showingPairedComputers = true
            } else {
                agentAction = pendingAgentAction
            }
            pendingAgentAction = nil
        }) {
            if let agent = selectedAgent {
                MobileAgentActionsSheet(
                    agent: agent,
                    allowsViewingScreen: state.agentHub.remoteAccess.allowsViewing,
                    supportsLiveBrowser: state.agentHub.supportsLiveBrowser == true
                        && state.agentHub.workspaceID != nil && agent.primarySessionId != nil,
                    hasEvents: state.agentHub.hooks != nil,
                    hasPhoneMessages: !agent.profile.phoneMessages.isEmpty,
                    onAction: { action in
                        pendingAgentAction = action
                        showingAgentActions = false
                    },
                    onClose: { showingAgentActions = false }
                )
                .equatable()
                .environmentObject(state)
            }
        }
        .sheet(isPresented: $showingPairedComputers, onDismiss: {
            let action = afterComputerPickerDismiss
            afterComputerPickerDismiss = nil
            action?()
        }) {
            MobilePairedComputersView(onSelect: { desktop in
                await state.switchPairedDesktop(desktop)
                afterComputerPickerDismiss = onOpenRemote
                showingPairedComputers = false
            }, onPair: {
                afterComputerPickerDismiss = onPair
                showingPairedComputers = false
            })
            .mobileSheetPresentation()
        }
        .sheet(item: $editing, onDismiss: {
            guard let createdAgent else { return }
            self.createdAgent = nil
            switch createdAgent {
            case .mac(let id): selection = id.uuidString
            case .remote(let id): open(.remote(id))
            }
        }) { draft in
            MobileAgentEditorSheet(draft: draft) { saved in
                if draft.isNew { createdAgent = saved }
            }
            .environmentObject(state)
            .mobileSheetPresentation([.large])
        }
        .confirmationDialog(
            "Delete agent and its schedules, memory, and jobs?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible,
            presenting: deleting
        ) { agent in
            Button("Delete \(agent.profile.displayName)", role: .destructive) { delete(agent) }
        } message: { _ in
            Text("Its conversations stay in history and search on your Mac.")
        }
        .alert("Could Not Delete Agent", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
        .overlay {
            if let status {
                ProgressView(status)
                    .padding()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
    }

    private func open(_ chat: FlowcyAgentView.Destination) {
        if case .remote(let id) = chat, !RemoteAgents.contacts.contains(where: { $0.id == id }) { return }
        remember(chat)
        destination = chat
    }

    private func remember(_ chat: FlowcyAgentView.Destination) {
        guard let accountID = cloud.activeAccountID else { return }
        let route: SavedChat.Route
        switch chat {
        case .conversation(let conversation): route = .cloud(conversation.id)
        case .earlier(let id): route = .earlier(id)
        case .remote(let id): route = .remote(id)
        }
        if let encoded = SavedChat(accountID: accountID, route: route).encoded { selection = encoded }
    }

    private func newAgent() {
        let count = state.agentHub.agents.count
        let pets = MobilePetPreset.allCases
        let profile = AgentProfile(name: "", colorHex: AgentProfile.palette[count % AgentProfile.palette.count],
                                   petLookId: pets[count % pets.count].rawValue)
        editing = MobileAgentEditorDraft(profile: profile, isNew: true)
    }

    private func delete(_ agent: AgentHubAgent) {
        deleting = nil
        status = String(localized: "Deleting \(agent.profile.displayName)…")
        Task {
            do {
                _ = try await state.performAgentRequest(.init(operation: .deleteAgent, agentID: agent.id))
                if selection == agent.id.uuidString { selection = "" }
                MobileHaptics.connected()
            } catch {
                self.error = error.localizedDescription
                MobileHaptics.connectionError()
            }
            status = nil
        }
    }
}

@MainActor
enum MobileAgentPictures {
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 100
        return cache
    }()

    static func image(_ agent: AgentHubAgent, host: String) -> UIImage? {
        image(agent.avatarPNG, agentID: agent.id, host: host)
    }

    static func image(_ png: Data?, agentID: UUID, host: String) -> UIImage? {
        guard let data = png, data.count <= AgentHubAgent.maximumAvatarBytes else { return nil }
        let digest = Data(SHA256.hash(data: data)).base64EncodedString()
        let key = "\(host)/\(agentID)/\(digest)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int, (1...256).contains(width),
              let height = props[kCGImagePropertyPixelHeight] as? Int, (1...256).contains(height),
              let frame = CGImageSourceCreateImageAtIndex(source, 0, nil),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        let image = UIImage(cgImage: frame, scale: CGFloat(max(width, height)) / 28, orientation: .up)
        cache.setObject(image, forKey: key)
        return image
    }
}

// MARK: - Requests

enum MobileAgentRequestError: LocalizedError {
    case timedOut
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .timedOut: String(localized: "The Mac has not confirmed the change. Check RxCode on your Mac before retrying.")
        case .failed(let message): message.isEmpty ? String(localized: "The Mac could not complete the request.") : message
        }
    }
}

extension MobileAppState {
    func sendAgentPayload(_ payload: RxCodeSync.Payload) async throws {
        guard isPaired else { throw URLError(.notConnectedToInternet) }
        try await client.send(payload, toHex: pairedDesktopPubkey)
    }

    /// Sends `request` and waits for the Mac's matching result.
    func performAgentRequest(_ request: AgentRequestPayload, timeout: Duration = .seconds(30)) async throws -> AgentResultPayload {
        let id = request.clientRequestID
        let result = try await withThrowingTaskGroup(of: AgentResultPayload?.self) { group in
            group.addTask { @MainActor in
                // Replay the latest result if it arrived before subscription.
                for await result in self.agentResults.values where result?.clientRequestID == id {
                    return result
                }
                return nil
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw MobileAgentRequestError.timedOut
            }
            defer { group.cancelAll() }
            try await sendAgentPayload(.agentRequest(request))
            guard let first = try await group.next(), let result = first else { throw MobileAgentRequestError.timedOut }
            return result
        }
        guard result.ok else { throw MobileAgentRequestError.failed(result.error ?? "") }
        return result
    }
}
