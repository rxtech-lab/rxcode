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

/// Hosts supply data and actions. The navigation, transcript, composer and sheets
/// stay in the same hierarchy while a conversation is loading or streaming.
struct MobileAgentConversationView: View {
    struct Paired {
        let agent: AgentHubAgent
        let onDelete: () -> Void
        let onBack: () -> Void
        let onPair: () -> Void
        let onOpenRemote: () -> Void
    }

    enum Source {
        case paired(Paired)
        case runtime(MobileRuntimeAgentSource)
    }

    @EnvironmentObject private var state: MobileAppState
    @Environment(\.dismiss) private var dismiss
    let source: Source
    @State private var startedSessionID: String?
    @State private var showingActions = false
    @State private var pendingAction: MobileAgentAction?
    @State private var confirmsClear = false

    private var paired: Paired? {
        guard case .paired(let host) = source else { return nil }
        return host
    }

    private var runtime: MobileRuntimeAgentSource? {
        guard case .runtime(let host) = source else { return nil }
        return host
    }

    private var sessionID: String? {
        runtime?.contact.id ?? paired?.agent.primarySessionId ?? startedSessionID
    }

    private var menu: MobileAgentMenu {
        switch source {
        case .paired(let host): .init(agent: host.agent, state: state, hasSession: sessionID != nil)
        case .runtime(let host):
            .init(contact: host.contact, canStart: host.input.actions.canStart, activity: host.input.actions.activity)
        }
    }

    var body: some View {
        let menu = menu
        let identity = menu.identity
        // This key is local to the draft. Only a real session may subscribe to the Mac.
        let key = sessionID ?? "agent-draft:\(identity.profile.id)"
        MobileChatView(sessionID: key, showsThreadToolbar: false, agentIdentity: identity,
                       onAgentSessionStarted: sessionID == nil ? { startedSessionID = $0 } : nil,
                       attachmentAgent: paired?.agent, runtimeAgent: runtime)
            .id(key)
            .environment(\.isAgentConversation, true)
            .environment(\.showsTranscriptMessageSlider, false)
            .environment(\.agentAppDestination, { id, _ in
                AnyView(MobileAgentApps(owner: menu.appOwner, selected: id, runtime: runtime?.contact))
            })
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden()
            .toolbar {
                MobileAgentToolbar(onBack: back) {
                    MobileAgentTitleButton(name: identity.profile.displayName, onOpen: { showingActions = true }) {
                        identity.avatar.clipShape(Circle())
                    }
                    .disabled(!menu.canOpen)
                }
                trailingControls
            }
            // Present outside the toolbar so message updates never reset a scrolled list.
            .sheet(isPresented: $showingActions, onDismiss: performSelection) {
                MobileAgentActionsSheet(menu: menu, sessionID: sessionID, runtimeActions: runtime?.input.actions) { action in
                    pendingAction = action
                    showingActions = false
                }
                .equatable()
            }
            .modifier(MobileAgentSessionControls(agent: paired?.agent, sessionID: sessionID,
                startedSessionID: $startedSessionID, confirmsClear: $confirmsClear))
            .onChange(of: runtime?.contact.isConnected) {
                if runtime?.contact.isConnected == false {
                    pendingAction = nil
                    showingActions = false
                }
            }
    }

    private func back() {
        if let paired { paired.onBack() }
        else { MobileHaptics.buttonTap(); dismiss() }
    }

    @ToolbarContentBuilder private var trailingControls: some ToolbarContent {
        if let agent = paired?.agent {
            ToolbarItem(placement: .topBarTrailing) {
                RuntimeDestinationPicker(agent: agent.profile, config: agent.profile.agent) {
                    guard let id = agent.profile.petLookId, MobilePetPreset(rawValue: id) == nil else { return nil }
                    return agent.petSpritePNG ?? agent.avatarPNG
                }
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            if let host = runtime, host.contact.canChat {
                MobileCallButton(name: host.contact.name, canCall: host.input.actions.canCall, dial: host.input.actions.call)
            } else if let agent = paired?.agent, agent.capacities?.contains("voiceChat") != false,
                      let desktop = state.activePairedDesktop, desktop.voiceCalls?.supports(.phone) == true,
                      let sessionID, let session = state.sessionSummary(sessionID: sessionID),
                      !session.isArchived, let provider = session.voiceProvider {
                MobileVoiceCallButton(target: .init(
                    conversation: .thread(projectID: session.projectId, sessionID: session.id,
                                          provider: provider, workspaceID: session.voiceWorkspaceID),
                    title: session.title, agentProfileID: agent.id
                ), name: agent.profile.displayName, desktop: desktop, agent: agent)
            }
        }
    }

    // Only actions that leave the menu wait for the sheet to finish dismissing.
    private func performSelection() {
        defer { pendingAction = nil }
        guard let item = pendingAction, menu.canOpen else { return }
        if let host = runtime {
            if item == .newConversation, host.input.actions.canStart { host.input.actions.newConversation() }
        } else if let paired {
            switch item {
            case .viewScreen:
                if paired.agent.capacities?.contains("remoteDesktop") != false && state.agentHub.remoteAccess.allowsViewing {
                    state.showingAgentScreen = true
                }
            case .clearMessages: confirmsClear = true
            case .delete: paired.onDelete()
            case .pairRuntime: paired.onPair()
            case .openMac(let desktop):
                Task {
                    await state.switchPairedDesktop(desktop)
                    paired.onOpenRemote()
                }
            case .newConversation: break
            }
        }
    }
}

/// Paired session updates never use a profile ID supplied by a different host.
private struct MobileAgentSessionControls: ViewModifier {
    @EnvironmentObject private var state: MobileAppState
    let agent: AgentHubAgent?
    let sessionID: String?
    @Binding var startedSessionID: String?
    @Binding var confirmsClear: Bool

    func body(content: Content) -> some View {
        content
            .agentMessageDeletion(conversationID: sessionID, enabled: agent != nil && state.isPaired && sessionID != nil) {
                [peer = state.pairedDesktopPubkey, sessionID] deletion in
                guard agent != nil, let sessionID, state.pairedDesktopPubkey == peer else { throw CancellationError() }
                let result = try await state.performAgentRequest(.init(
                    operation: .deleteMessage, messageDeletion: deletion,
                    messageSessionID: state.resolveSessionID(sessionID)
                ))
                if state.pairedDesktopPubkey == peer {
                    state.applyAgentMessageDeletion(deletion, session: result.sessionID ?? sessionID)
                }
            }
            .confirmClearingAgentMessages(isPresented: $confirmsClear, agentName: agent?.profile.displayName ?? "") {
                guard let agent else { return }
                var request = AgentRequestPayload(operation: .clearMessages, agentID: agent.id)
                request.previousMessageClearID = agent.profile.lastMessageClearID
                _ = try await state.performAgentRequest(request)
                state.agentOutbox.removeAll(for: agent.id)
                startedSessionID = nil
            }
            .onChange(of: agent?.profile.lastMessageClearID) { startedSessionID = nil }
            .onChange(of: agent.flatMap { state.agentOutbox.conversations[$0.id] }) { _, session in
                if let session { startedSessionID = session }
            }
            .onChange(of: agent?.primarySessionId) { _, id in
                if id != nil { startedSessionID = nil }
            }
    }
}

enum MobileAgentAction: Equatable {
    case newConversation, viewScreen, clearMessages, delete, pairRuntime, openMac(PairedDesktop)
}

enum AgentMenuPage: Hashable {
    case feature(AgentCapacity), model, avatar, liveBrowser, pairedComputers

    var isEditor: Bool { self == .feature(.editAgent) || self == .model || self == .avatar }
}

private struct MobileAgentAccessView: View {
    @Environment(\.dismiss) private var dismiss
    let contact: RemoteAgentContact
    var browser = false
    @State private var key: String?
    @State private var action = FlowcyCloudAction()

    var body: some View {
        ContentUnavailableView {
            if !browser && contact.needsAgentAccess {
                Label("Agent Access Required", systemImage: "lock")
            } else {
                Label("Runtime Feature Unavailable", systemImage: "server.rack")
            }
        } description: {
            if !browser && contact.needsAgentAccess {
                Text("On an administrator’s device, open \(contact.machineName) → Paired Devices and Permissions. Select this device and enable “Manage agents, skills and MCP”.")
                if let key { Text(verbatim: key).monospaced().textSelection(.enabled) }
            } else if browser {
                Text("Update \(contact.machineName) to a version that supports Live Browser.")
            } else {
                Text("Check that \(contact.machineName) is up to date and this device has access to agents and tasks.")
            }
        } actions: {
            Button("Refresh Access", systemImage: "arrow.clockwise") {
                MobileHaptics.buttonTap()
                action.run("Checking access…") {
                    try await contact.refreshAccess()
                    dismiss()
                }
            }.buttonStyle(.glassProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { key = contact.deviceLabel }
        .flowcyCloudFeedback(action)
    }
}

/// Only changes to the displayed capabilities should invalidate a sheet while
/// messages stream in. Destinations observe their own live data.
struct MobileAgentMenu: Equatable {
    let identity: MobileAgentIdentity
    var name: String { identity.profile.displayName }
    var modelLabel: String { identity.modelLabel }
    let contact: RemoteAgentContact?
    let mailboxID: UUID
    let capacities: [String]?
    let allowsViewingScreen: Bool
    let supportsLiveBrowser: Bool
    let hasEvents: Bool
    let hasPhoneMessages: Bool
    let canStart: Bool

    var appOwner: String { contact?.appOwner ?? mailboxID.uuidString }
    var canOpen: Bool { contact.map { $0.canEdit || $0.canChat } ?? true }

    init(agent: AgentHubAgent, state: MobileAppState, hasSession: Bool) {
        identity = .init(agent: agent, state: state)
        contact = nil
        mailboxID = agent.id
        capacities = agent.capacities
        allowsViewingScreen = state.agentHub.remoteAccess.allowsViewing
        supportsLiveBrowser = hasSession && state.agentHub.supportsLiveBrowser == true && state.agentHub.workspaceID != nil
        hasEvents = state.agentHub.hooks != nil
        hasPhoneMessages = !agent.profile.phoneMessages.isEmpty
        canStart = false
    }

    init(contact: RemoteAgentContact, canStart: Bool, activity: AgentActivity = .idle) {
        identity = .init(contact: contact, activity: activity)
        self.contact = contact
        mailboxID = contact.mailboxID
        capacities = nil
        allowsViewingScreen = false
        supportsLiveBrowser = contact.supportsLiveBrowser
        hasEvents = true
        hasPhoneMessages = false
        self.canStart = canStart
    }

    private func hasSameProfile(as other: Self) -> Bool {
        switch (contact, other.contact) {
        case let (lhs?, rhs?): lhs.hasSameProfile(as: rhs)
        case (nil, nil): identity.profile == other.identity.profile
        default: false
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.hasSameProfile(as: rhs) && lhs.modelLabel == rhs.modelLabel
            && lhs.capacities == rhs.capacities && lhs.allowsViewingScreen == rhs.allowsViewingScreen
            && lhs.supportsLiveBrowser == rhs.supportsLiveBrowser && lhs.hasEvents == rhs.hasEvents
            && lhs.hasPhoneMessages == rhs.hasPhoneMessages && lhs.canStart == rhs.canStart
            && lhs.contact?.canChat == rhs.contact?.canChat && lhs.contact?.canEdit == rhs.contact?.canEdit
            && lhs.contact?.canEditAvatar == rhs.contact?.canEditAvatar
            && lhs.contact?.sharesArtwork == rhs.contact?.sharesArtwork
            && lhs.contact?.needsAgentAccess == rhs.contact?.needsAgentAccess
            && lhs.contact?.machineName == rhs.contact?.machineName
    }
}

struct MobileAgentActionsSheet: View, Equatable {
    @Environment(FlowcyAgentState.self) private var cloud
    @EnvironmentObject private var state: MobileAppState
    let menu: MobileAgentMenu
    var sessionID: String?
    var runtimeActions: RemoteAgentChatActions?
    let select: (MobileAgentAction?) -> Void
    @State private var path: [AgentMenuPage] = []

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.menu == rhs.menu && lhs.sessionID == rhs.sessionID
            && lhs.runtimeActions?.liveBrowserRunID == rhs.runtimeActions?.liveBrowserRunID
    }

    func managed(navigate: @escaping (AgentMenuPage) -> Void) -> LocalAgent {
        var ops = AgentOperations()
        if menu.canOpen {
            var pages: [AgentCapacity] = [.editAgent, .email, .apps, .memory, .subagents, .schedules]
            if menu.hasEvents { pages.append(.events) }
            if menu.contact?.canChat != false { pages.append(.activity) }
            if menu.hasPhoneMessages { pages.append(.messages) }
            for feature in pages {
                ops.register(feature) { navigate(.feature(feature)) }
            }
            if menu.contact == nil {
                ops.register(.remoteDesktop, enabled: menu.allowsViewingScreen) { select(.viewScreen) }
                ops.register(.clearMessages) { select(.clearMessages) }
                ops.register(.deleteAgent) { select(.delete) }
            }
        }
        return LocalAgent(name: menu.name, avatar: menu.identity.avatar.source, capacities: menu.capacities, operations: ops)
    }

    var body: some View {
        let agent = managed { path.append($0) }
        AgentActionsSheet(agent: agent, path: $path, close: { select(nil) }) {
            if agent.enabled(.editAgent) {
                Section {
                    Button { choose(.model) } label: {
                        LabeledContent {
                            Text(menu.modelLabel).foregroundStyle(.secondary).lineLimit(1)
                        } label: {
                            Label("Agent Model", systemImage: "cpu")
                        }
                    }
                    .accessibilityIdentifier("agent-model-settings")
                    Button("Avatar Studio", systemImage: "person.crop.circle.badge.plus") { choose(.avatar) }
                        .accessibilityIdentifier("agent-avatar-studio")
                } footer: {
                    if let contact = menu.contact, contact.needsAgentAccess {
                        Text("To make changes, enable “Manage agents, skills and MCP” in Paired Devices and Permissions on \(contact.machineName).")
                    }
                }
            }
            Section("Devices") {
                if menu.supportsLiveBrowser || menu.contact?.canChat == true {
                    Button("Live Browser", systemImage: "safari") { choose(.liveBrowser) }
                        .accessibilityIdentifier("agent-live-browser")
                }
                if menu.contact == nil {
                    Button("Paired Runtimes", systemImage: "desktopcomputer") { choose(.pairedComputers) }
                        .accessibilityIdentifier("agent-paired-macs")
                }
            }
            if menu.contact?.canChat == true {
                Section {
                    Button("New Conversation", systemImage: "square.and.pencil") {
                        MobileHaptics.buttonTap()
                        select(.newConversation)
                    }
                    .disabled(!menu.canStart)
                }
            }
        } destination: { page in
            destination(page)
        }
        .onChange(of: menu.contact?.canEdit) {
            if menu.contact?.canEdit == false, path.first?.isEditor == true { path.removeAll() }
        }
        .onChange(of: menu.contact?.canEditAvatar) {
            if menu.contact?.canEditAvatar == false, path.first == .avatar { path.removeAll() }
        }
        .onChange(of: menu.supportsLiveBrowser) { closeBrowser() }
        .onChange(of: sessionID) { closeBrowser() }
        .onChange(of: menu.contact == nil ? state.agentHub.workspaceID : nil) { closeBrowser() }
    }

    private func closeBrowser() {
        if path.first == .liveBrowser { path.removeAll() }
    }

    private func choose(_ page: AgentMenuPage) {
        MobileHaptics.buttonTap()
        path.append(page)
    }

    @ViewBuilder private func destination(_ page: AgentMenuPage) -> some View {
        let profile = menu.identity.profile
        if let contact = menu.contact, page.isEditor, !contact.canEdit || (page == .avatar && !contact.canEditAvatar) {
            MobileAgentAccessView(contact: contact)
        } else {
            switch page {
            case .feature(.editAgent), .model:
                MobileAgentEditorSheet(draft: .init(profile: profile, isNew: false),
                    runtime: menu.contact.map { AgentRuntimeSelection(editing: $0) },
                    showModels: page == .model, embedded: true) { _ in }
            case .avatar:
                MobileAgentAvatarPicker(profile: profile, contact: menu.contact,
                    sharesArtwork: menu.contact?.sharesArtwork == true,
                    paired: menu.contact == nil ? state.agentHub.agent(id: profile.id) : nil, embedded: true) {
                    [peer = state.pairedDesktopPubkey] look, draft in
                    if let contact = menu.contact {
                        try await contact.saveAvatar(look: look, artwork: draft?.png)
                    } else {
                        guard state.pairedDesktopPubkey == peer, state.isPaired,
                              var profile = state.agentHub.agent(id: profile.id)?.profile else {
                            throw MobileAgentRequestError.failed("Reconnect to the original Mac.")
                        }
                        profile.petLookId = look
                        profile.updatedAt = .now
                        _ = try await state.performAgentRequest(.init(operation: .updateAgent, agent: profile, agentID: profile.id))
                    }
                }
            case .liveBrowser:
                if let contact = menu.contact {
                    if contact.supportsLiveBrowser {
                        MobileRuntimeLiveBrowser(contact: contact, runID: runtimeActions?.liveBrowserRunID)
                    } else {
                        MobileAgentAccessView(contact: contact, browser: true)
                    }
                } else if menu.supportsLiveBrowser, let sessionID, let workspaceID = state.agentHub.workspaceID {
                    MobileLiveBrowserView(agentID: profile.id, threadID: sessionID, workspaceID: workspaceID)
                        .id(sessionID)
                }
            case .pairedComputers:
                MobilePairedComputersView(onSelect: { select(.openMac($0)) }, onPair: { select(.pairRuntime) }, embedded: true)
            case .feature(let feature):
                resource(feature)
            }
        }
    }

    @ViewBuilder private func resource(_ page: AgentCapacity) -> some View {
        let agentID = menu.mailboxID
        switch page {
        case .apps: MobileAgentApps(owner: menu.appOwner, runtime: menu.contact)
        case .email:
            LocalAgentMailboxView(id: agentID, name: menu.name, api: cloud.cloudTransport as? CloudAgentClient)
                .id(cloud.activeAccountID)
        case _ where menu.contact != nil:
            if let destination = runtimeActions?.destination(page) {
                destination
            } else if let contact = menu.contact {
                MobileAgentAccessView(contact: contact)
            }
        case .subagents: MobileAgentJobsView(agentID: agentID, assignments: true)
        case .activity: MobileAgentJobsView(agentID: agentID)
        case .memory: MobileAgentMemoryView(agentID: agentID)
        case .schedules: MobileAgentSchedulesView(agentID: agentID)
        case .events: MobileAgentEventsView(agentID: agentID).navigationTitle("Events")
        case .messages: MobileAgentMessagesView(agentID: agentID)
        default: EmptyView()
        }
    }
}

struct AgentActionsSheet<Extra: View, Destination: View>: View {
    let agent: any AgentInterface
    @Binding var path: [AgentMenuPage]
    let close: () -> Void
    @ViewBuilder let extra: () -> Extra
    @ViewBuilder let destination: (AgentMenuPage) -> Destination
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
            .listSectionSpacing(.compact)
            .accessibilityIdentifier("agent-actions-list")
            .navigationTitle(agent.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { doneButton }
            .navigationDestination(for: AgentMenuPage.self) { page in
                destination(page).toolbar {
                    if !page.isEditor { doneButton }
                }
            }
        }
        .onChange(of: path) { if !path.isEmpty { detent = .large } }
        .onChange(of: activePageEnabled) {
            if !activePageEnabled { path.removeAll() }
        }
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationDragIndicator(.hidden)
        .interactiveDismissDisabled(true)
    }

    private var activePageEnabled: Bool {
        switch path.first {
        case .feature(let feature): agent.enabled(feature)
        case .avatar, .model: agent.enabled(.editAgent)
        default: true
        }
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
