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

// MARK: - Conversation

/// One agent's ongoing conversation. Like the Mac's Agents tab it never ends:
/// every message continues the same thread, which the Mac shares too.
struct MobileAgentConversationView: View {
    @EnvironmentObject private var state: MobileAppState
    let agent: AgentHubAgent
    /// An action picked in the agent actions sheet, performed here.
    @Binding var action: MobileAgentAction?
    let onEdit: () -> Void
    let onDelete: () -> Void
    /// The thread the first message started, until the Mac's hub update links it.
    @State private var startedSessionID: String?
    @State private var confirmsClear = false
    @State private var showingBrowser = false

    private var sessionID: String? { agent.primarySessionId ?? startedSessionID }

    var body: some View {
        Group {
            if let sessionID {
                MobileChatView(sessionID: sessionID, showsThreadToolbar: false, attachmentAgent: agent)
                    .environment(\.agentAppDestination, { id, _ in
                        AnyView(MobileAgentApps(owner: agent.id.uuidString, selected: id))
                    })
                    .agentMessageDeletion(conversationID: sessionID, enabled: state.isPaired) { [peer = state.pairedDesktopPubkey] deletion in
                        guard state.pairedDesktopPubkey == peer else { throw CancellationError() }
                        let result = try await state.performAgentRequest(.init(
                            operation: .deleteMessage, messageDeletion: deletion,
                            messageSessionID: state.resolveSessionID(sessionID)
                        ))
                        if state.pairedDesktopPubkey == peer {
                            state.applyAgentMessageDeletion(deletion, session: result.sessionID ?? sessionID)
                        }
                    }
                    .id(sessionID)
            } else {
                MobileAgentFirstMessageView(agent: agent) { startedSessionID = $0 }
            }
        }
        .toolbar {
            if agent.capacities?.contains("voiceChat") != false,
               let desktop = state.activePairedDesktop, desktop.voiceCalls?.supports(.phone) == true,
               let sessionID, let session = state.sessionSummary(sessionID: sessionID),
               !session.isArchived, let provider = session.voiceProvider {
                ToolbarItem(placement: .topBarTrailing) {
                    MobileVoiceCallButton(target: .init(
                        conversation: .thread(projectID: session.projectId, sessionID: session.id,
                                              provider: provider, workspaceID: session.voiceWorkspaceID),
                        title: session.title, agentProfileID: agent.id
                    ), name: agent.profile.displayName, desktop: desktop, agent: agent)
                }
            }
        }
        .sheet(isPresented: $showingBrowser) {
            if let sessionID, let workspaceID = state.agentHub.workspaceID {
                MobileLiveBrowserView(agentID: agent.id, threadID: sessionID, workspaceID: workspaceID)
                    .id(sessionID)
            }
        }
        .onChange(of: sessionID) { showingBrowser = false }
        .onChange(of: state.agentHub.workspaceID) { showingBrowser = false }
        .onChange(of: state.agentHub.supportsLiveBrowser) {
            if state.agentHub.supportsLiveBrowser != true { showingBrowser = false }
        }
        .onChange(of: action) { _, picked in
            guard let picked else { return }
            action = nil
            perform(picked)
        }
        .confirmClearingAgentMessages(isPresented: $confirmsClear, agentName: agent.profile.displayName) {
            var request = AgentRequestPayload(operation: .clearMessages, agentID: agent.id)
            request.previousMessageClearID = agent.profile.lastMessageClearID
            _ = try await state.performAgentRequest(request)
            state.agentOutbox.removeAll(for: agent.id)
            startedSessionID = nil
        }
        .onChange(of: agent.profile.lastMessageClearID) { startedSessionID = nil }
        .onChange(of: state.agentOutbox.conversations[agent.id]) { _, session in
            if let session { startedSessionID = session }
        }
        .onChange(of: agent.primarySessionId) { _, id in
            if id != nil { startedSessionID = nil }
        }
    }

    private func perform(_ action: MobileAgentAction) {
        switch action {
        case .edit: onEdit()
        case .liveBrowser:
            showingBrowser = sessionID != nil && state.agentHub.supportsLiveBrowser == true
        case .viewScreen:
            if agent.capacities?.contains("remoteDesktop") != false && state.agentHub.remoteAccess.allowsViewing {
                state.showingAgentScreen = true
            }
        case .clearMessages: confirmsClear = true
        case .delete: onDelete()
        case .pairedComputers: break // Presented by the Agent tab after the actions sheet closes.
        }
    }
}

/// Adapt the runtime's conversation and permissions to the mobile agent views.
/// A profile can also exist on the Mac, so never use its Mac session or outbox.
struct MobileRemoteAgentConversation: View {
    @Environment(\.dismiss) private var dismiss
    let contact: RemoteAgentContact
    let content: RemoteAgentChatContent
    @State private var showingActions = false
    @State private var editing = false
    @State private var pendingAction: (() -> Void)?

    private var actions: RemoteAgentChatActions? {
        guard case .conversation(let input) = content else { return nil }
        return input.actions
    }

    private var canOpenActions: Bool {
        switch content {
        case .placeholder(_, let isLoading): contact.canEdit && !isLoading
        case .conversation: contact.canEdit || contact.canChat
        }
    }

    private func transcriptItems(_ input: RemoteAgentInput) -> [ChatTranscriptListItem] {
        var items = ChatTranscriptListItem.items(for: input.messages, agentConversation: true)
        if contact.canChat, input.actions.activity == .working, input.messages.last?.role == .user {
            items.append(.accessory(.init(id: ChatTranscriptListItem.agentTypingAccessoryID, kind: .streamingIndicator)))
        }
        return items
    }

    private var managed: LocalAgent {
        var ops = AgentOperations()
        if contact.canEdit { ops.register(.editAgent) { perform { editing = true } } }
        if let actions, contact.canChat {
            ops.register(.activity) { perform(actions.history) }
            if let schedules = actions.schedules { ops.register(.schedules) { perform(schedules) } }
            if let hooks = actions.hooks { ops.register(.events) { perform(hooks) } }
        }
        return LocalAgent(name: contact.name, avatar: contact.mobileAvatar, operations: ops)
    }

    var body: some View {
        VStack(spacing: 0) {
            switch content {
            case .placeholder(let placeholder, _):
                placeholder
            case .conversation(let input):
                if input.messages.isEmpty {
                    MobileAgentIntroduction(profile: contact.profile, modelLabel: contact.modelLabel,
                                            greeting: "Say hello to start the conversation.") {
                        RemoteAgentAvatar(contact: contact, size: 72)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    }
                } else {
                    MobileAgentTranscript(
                        items: transcriptItems(input),
                        isStreaming: input.isStreaming, accessibilityIdentifier: "chat-message-list"
                    ) { _ in EmptyView() }
                }
                input.controls
                MobileAgentComposer(quote: input.replyQuote.wrappedValue, clearQuote: { input.replyQuote.wrappedValue = nil }) {
                    MobileInputBar(
                        text: input.text, isStreaming: input.isStreaming, onSend: input.send, onStop: input.stop,
                        prompt: String(localized: "Message…"), clearsTextOnSend: false,
                        messageHistory: { ComposerMessageHistory.agentMessages(in: input.messages) },
                        sendEnabled: input.canSend
                    )
                }
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden()
        .toolbar {
            MobileAgentToolbar(onBack: {
                MobileHaptics.buttonTap()
                dismiss()
            }) {
                MobileAgentTitleButton(name: contact.name, onOpen: { showingActions = true }) {
                    RemoteAgentAvatar(contact: contact, size: 40, activity: actions?.activity ?? .idle)
                        .clipShape(Circle())
                }
                .disabled(!canOpenActions)
            }
            if let actions, contact.canChat {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Voice Chat", systemImage: "phone") {
                        MobileHaptics.buttonTap()
                        actions.call()
                    }
                    .disabled(!actions.canCall)
                }
            }
        }
        .sheet(isPresented: $showingActions, onDismiss: {
            pendingAction?()
            pendingAction = nil
        }) {
            AgentActionsSheet(agent: managed, path: .constant([]), close: { showingActions = false }) {
                if let actions, contact.canChat {
                    Section {
                        Button("New Conversation", systemImage: "square.and.pencil") {
                            MobileHaptics.buttonTap()
                            perform(actions.newConversation)
                        }
                        .disabled(!actions.canStart)
                    }
                }
            } destination: { _ in EmptyView() }
        }
        .sheet(isPresented: $editing) { contact.mobileEditor }
    }

    private func perform(_ action: @escaping () -> Void) {
        pendingAction = action
        showingActions = false
    }
}

/// Actions from the agent actions sheet that leave it; pages push inside it.
enum MobileAgentAction: Equatable {
    case edit, viewScreen, liveBrowser, pairedComputers, clearMessages, delete
}

/// The agent's actions, presented as a sheet. Pages (Subagents, Memory, …)
/// push inside the sheet; actions that open something else close it first.
/// `Equatable` over its display fields so chat stream updates don't re-render
/// the list while it's open; pushed pages observe app state themselves.
struct MobileAgentActionsSheet: View, Equatable {
    @Environment(FlowcyAgentState.self) private var cloud
    @EnvironmentObject private var state: MobileAppState
    let agent: AgentHubAgent
    private var agentID: UUID { agent.id }
    private var agentName: String { agent.profile.displayName }
    let allowsViewingScreen: Bool
    let supportsLiveBrowser: Bool
    let hasEvents: Bool
    let hasPhoneMessages: Bool
    let onAction: (MobileAgentAction) -> Void
    let onClose: () -> Void
    @State private var path: [AgentCapacity] = []

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.agentID == rhs.agentID
            && lhs.agentName == rhs.agentName
            && lhs.agent.capacities == rhs.agent.capacities
            && lhs.allowsViewingScreen == rhs.allowsViewingScreen
            && lhs.supportsLiveBrowser == rhs.supportsLiveBrowser
            && lhs.hasEvents == rhs.hasEvents
            && lhs.hasPhoneMessages == rhs.hasPhoneMessages
    }

    private var managed: LocalAgent {
        var ops = AgentOperations()
        ops.register(.editAgent) { onAction(.edit) }
        ops.register(.remoteDesktop, enabled: allowsViewingScreen) { onAction(.viewScreen) }
        ops.register(.subagents) { path.append(.subagents) }
        ops.register(.activity) { path.append(.activity) }
        ops.register(.memory) { path.append(.memory) }
        ops.register(.email) { path.append(.email) }
        ops.register(.apps) { path.append(.apps) }
        ops.register(.schedules) { path.append(.schedules) }
        if hasEvents { ops.register(.events) { path.append(.events) } }
        if hasPhoneMessages { ops.register(.messages) { path.append(.messages) } }
        ops.register(.clearMessages) { onAction(.clearMessages) }
        ops.register(.deleteAgent) { onAction(.delete) }
        return agent.managedAgent(state: state, operations: ops)
    }

    var body: some View {
        AgentActionsSheet(agent: managed, path: $path, close: onClose) {
            Section("Devices") {
                if supportsLiveBrowser {
                    Button("Live Browser", systemImage: "safari") {
                        MobileHaptics.buttonTap()
                        onAction(.liveBrowser)
                    }
                    .accessibilityIdentifier("agent-live-browser")
                }
                Button("Paired Runtimes", systemImage: "desktopcomputer") {
                    MobileHaptics.buttonTap()
                    onAction(.pairedComputers)
                }
                .accessibilityIdentifier("agent-paired-macs")
            }
        } destination: { feature in
            destination(feature)
        }
    }

    @ViewBuilder
    private func destination(_ page: AgentCapacity) -> some View {
        switch page {
        case .subagents: MobileAgentJobsView(agentID: agentID, assignments: true)
        case .activity: MobileAgentJobsView(agentID: agentID)
        case .memory: MobileAgentMemoryView(agentID: agentID)
        case .apps: MobileAgentApps(owner: agentID.uuidString)
        case .schedules: MobileAgentSchedulesView(agentID: agentID)
        case .events: MobileAgentEventsView(agentID: agentID).navigationTitle("Events")
        case .email:
            LocalAgentMailboxView(id: agentID, name: agentName, api: cloud.cloudTransport as? CloudAgentClient)
                .id(cloud.activeAccountID)
        case .messages: MobileAgentMessagesView(agentID: agentID)
        default: EmptyView()
        }
    }
}

struct AgentActionsSheet<Extra: View, Destination: View>: View {
    let agent: any AgentInterface
    @Binding var path: [AgentCapacity]
    let close: () -> Void
    @ViewBuilder let extra: () -> Extra
    @ViewBuilder let destination: (AgentCapacity) -> Destination
    @State private var detent: PresentationDetent = .large

    var body: some View {
        NavigationStack(path: $path) {
            List {
                AgentActionList(agent, sections: [.agent]) { MobileHaptics.buttonTap() }
                extra()
                AgentActionList(agent, sections: [.workspace, .resources, .conversation, .management]) {
                    MobileHaptics.buttonTap()
                }
            }
            .accessibilityIdentifier("agent-actions-list")
            .navigationTitle(agent.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { doneButton }
            .navigationDestination(for: AgentCapacity.self) { feature in
                if agent.supports(feature) {
                    destination(feature).toolbar { doneButton }
                }
            }
        }
        .onChange(of: path) { if !path.isEmpty { detent = .large } }
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationDragIndicator(.hidden)
        .interactiveDismissDisabled(true)
    }

    private var doneButton: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            Button("Done") { MobileHaptics.buttonTap(); close() }
        }
    }
}

// MARK: - Agent pages

private struct MobileAgentJobsView: View {
    @EnvironmentObject private var state: MobileAppState
    let agentID: UUID
    var assignments = false
    @State private var retrying: AgentJob?
    @State private var cancelling: AgentJob?
    @State private var working = false
    @State private var actionError: String?

    var body: some View {
        let jobs = state.agentHub.jobs(for: agentID).filter { $0.isAssignment == assignments }
        List(jobs) { job in
            NavigationLink {
                if let key = job.sessionKey {
                    MobileChatView(sessionID: key)
                } else {
                    ScrollView {
                        MarkdownContentView(text: job.errorMessage ?? job.resultSummary ?? job.prompt).padding()
                    }
                    .navigationTitle(job.title)
                }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Label(job.title, systemImage: job.kind.systemImage)
                    if let presentation = job.presentation {
                        Text([presentation.ownerName, presentation.projectName].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                        Text(job.status.isActive ? presentation.phase.displayName : job.status.displayName)
                            .font(.caption)
                        if let detail = presentation.statusLine(title: job.title) {
                            Text(detail).font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        Text(job.status.displayName).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .contextMenu {
                if assignments && job.status.isActive {
                    if job.presentation?.phase == .deliveryUnconfirmed {
                        Button("Send Again…") { retrying = job }
                    }
                    Button("Cancel Assignment…", role: .destructive) { cancelling = job }
                }
            }
        }
        .overlay {
            if jobs.isEmpty {
                ContentUnavailableView(assignments ? "No Subagents Yet" : "No Activity Yet", systemImage: assignments ? "person.2" : "tray")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(assignments ? "Subagents" : "Activity")
        .overlay { if working { ProgressView().padding().background(.regularMaterial, in: Capsule()) } }
        .confirmationDialog("Send this assignment again?", isPresented: presented($retrying), presenting: retrying) { job in
            Button("Send Again") { perform(.retryJobDelivery, job: job) }
        } message: { _ in Text("The helper may already have acted. Check its thread before retrying.") }
        .confirmationDialog("Cancel this assignment?", isPresented: presented($cancelling), presenting: cancelling) { job in
            Button("Cancel Assignment", role: .destructive) { perform(.cancelJob, job: job) }
        }
        .alert("Could Not Update Assignment", isPresented: presented($actionError)) {
            Button("OK", role: .cancel) {}
        } message: { Text(actionError ?? "") }
    }

    private func presented<T>(_ item: Binding<T?>) -> Binding<Bool> {
        Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
    }

    private func perform(_ operation: AgentRequestPayload.Operation, job: AgentJob) {
        guard !working else { return }
        working = true
        MobileHaptics.buttonTap()
        Task {
            defer { working = false }
            do {
                _ = try await state.performAgentRequest(.init(operation: operation, agentID: agentID, jobID: job.id))
                MobileHaptics.connected()
            } catch {
                actionError = error.localizedDescription
                MobileHaptics.connectionError()
            }
        }
    }
}

private struct MobileAgentSchedulesView: View {
    @EnvironmentObject private var state: MobileAppState
    let agentID: UUID

    var body: some View {
        let tasks = state.agentHub.schedules(for: agentID)
        List(tasks) { task in
            LabeledContent(task.name, value: task.dueAt?.formatted() ?? task.cronExpression)
        }
        .overlay {
            if tasks.isEmpty {
                ContentUnavailableView("No Schedules", systemImage: "calendar")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Schedules")
    }
}

private struct MobileAgentMessagesView: View {
    @EnvironmentObject private var state: MobileAppState
    let agentID: UUID

    var body: some View {
        let notices = state.agentHub.agent(id: agentID)?.profile.phoneMessages ?? []
        List(notices) { notice in
            VStack(alignment: .leading, spacing: 4) {
                MarkdownContentView(text: notice.body, style: .rxCodeCompact)
                Text(notice.sentAt, format: .dateTime).font(.caption).foregroundStyle(.secondary)
                if let session = notice.sessionID {
                    NavigationLink("Open Conversation") { MobileChatView(sessionID: session) }
                }
            }
        }
        .overlay {
            if notices.isEmpty {
                ContentUnavailableView("No Messages", systemImage: "bell")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Messages from Agent")
    }
}
