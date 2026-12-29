import AgentManagementUI
import RxAgentManagement
import RxAuthSwift
import RxCodeChatKit
import RxCodeCore
import SwiftUI

/// The Agents tab: a sidebar to pick an agent (or the team overview and
/// workspace schedules) beside the selected page.
struct AgentHubView: View {
    private static let lastOpenedAgentKey = "lastOpenedAgentID"

    @Environment(AppState.self) private var state
    @Environment(WindowState.self) private var window
    @SceneStorage("agentHubSidebarVisible") private var showsSidebar = true
    @State private var page: AgentHubPage = .team
    @State private var draft: AgentProfile?
    @State private var editingRemote: RemoteAgentContact?
    @State private var remotePage: AgentCapacity?
    @State private var deleting: AgentProfile?
    @State private var archiving: CloudAgentContact?
    @State private var deletingGroup: CloudConversation?
    @State private var showsRemoteAccess = false
    @State private var status: String?
    @State private var cloud = DesktopCloudAgentDirectory()
    @State private var cloudSheet: CloudSheet?
    @State private var cloudError: String?
    @State private var projectGroupSheet: GroupDestination?
    @State private var needsProject = false

    private struct GroupDestination: Identifiable {
        let projectID: UUID
        let groupID: UUID?
        var id: UUID { groupID ?? projectID }
    }

    private enum CloudSheet: Identifiable {
        case newAgent, newGroup, signIn
        case edit(CloudAgentContact)
        case setup(CloudAgentContact)
        case renameGroup(CloudConversation)
        case editGroupMembers(CloudConversation)

        var id: String {
            switch self {
            case .newAgent: "new-agent"
            case .newGroup: "new-group"
            case .signIn: "sign-in"
            case .setup(let contact): "setup-\(contact.id)"
            case .edit(let contact): "edit-\(contact.id)"
            case .renameGroup(let group): "rename-\(group.id)"
            case .editGroupMembers(let group): "members-\(group.id)"
            }
        }
    }

    private var cloudAccountID: String? { state.isSignedIn ? state.rxUser?.id : nil }
    private var cloudAPI: CloudAgentClient? { cloud.accountID == cloudAccountID ? cloud.api : nil }

    private var remoteAgents: [DesktopRemoteAgent] {
        RemoteAgents.contacts.map { contact in
            DesktopRemoteAgent(contact: contact, select: { selectPage(.remoteAgent(contact.id)) },
                               edit: { editingRemote = contact })
        }
    }

    private var selection: Binding<AgentHubPage> {
        Binding(
            get: { window.showsWorkspaceConversation ? .conversations : page },
            set: selectPage
        )
    }

    var body: some View {
        workspace
            .confirmationDialog("Archive Agent?", isPresented: Binding(
                get: { archiving != nil }, set: { if !$0 { archiving = nil } }
            ), presenting: archiving) { contact in
                Button("Archive Agent", role: .destructive) { archive(contact) }
            }
            .confirmationDialog("Delete Group?", isPresented: Binding(
                get: { deletingGroup != nil }, set: { if !$0 { deletingGroup = nil } }
            ), presenting: deletingGroup) { group in
                Button("Delete Group", role: .destructive) { deleteGroup(group) }
            } message: { _ in
                Text("This permanently deletes the group and its message history.")
            }
            .alert("Cloud Agents", isPresented: Binding(
                get: { cloudError != nil }, set: { if !$0 { cloudError = nil } }
            )) {
                Button("OK", role: .cancel) { cloudError = nil }
            } message: {
                Text(cloudError ?? "")
            }
            .overlay { if let message = status ?? cloud.status { PetActionStatusOverlay(message: message) } }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("agent-hub-view")
    }

    private var workspace: some View {
        HStack(spacing: 0) {
            if showsSidebar {
                AgentHubSidebar(
                    page: selection,
                    onNew: newAgent,
                    onNewCloud: { cloudSheet = .newAgent },
                    onNewCloudGroup: { cloudSheet = .newGroup },
                    onGroup: openProjectGroup,
                    localAgent: managedAgent,
                    onRemoteAccess: { showsRemoteAccess = true },
                    cloud: cloudAPI == nil ? nil : cloud,
                    onSelectCloud: openCloudConversation,
                    cloudAgent: managedAgent,
                    onRetryAvatar: retryAvatar,
                    groupActions: groupActions,
                    remoteAgents: remoteAgents
                )
                .frame(width: 272)
                .transition(.move(edge: .leading))
                Rectangle().fill(ClaudeTheme.divider).frame(width: 1)
            }
            pageContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(ClaudeTheme.background)
        }
        .clipped()
        .runtimeAgentUpdates()
        .desktopRemoteAgentViews()
        .onAppear {
            if window.agentHubEntryRequested {
                restoreEntryPage()
            } else {
                syncPageWithWindow()
            }
        }
        .onChange(of: window.agentHubEntryRequested) { _, _ in restoreEntryPage() }
        .onChange(of: state.agentHubLoaded) { _, _ in restoreEntryPage() }
        .onChange(of: window.selectedProject?.id) { _, _ in syncPageWithWindow() }
        .onChange(of: window.currentSessionId) { _, _ in syncPageWithWindow() }
        .onChange(of: state.agentProfiles.map(\.id)) { _, ids in
            if case .agent(let id) = page, !ids.contains(id) { page = .team }
        }
        .onChange(of: RemoteAgents.contacts.map(\.id)) { _, ids in
            if case .remoteAgent(let id) = page, !ids.contains(id) { page = .team }
            if let editingRemote, !ids.contains(editingRemote.id) { self.editingRemote = nil }
        }
        .onChange(of: selection.wrappedValue) { _, destination in
            if destination == .team, cloudAPI != nil {
                Task { await cloud.refresh() }
            }
        }
        .task(id: cloudAccountID) {
            if cloud.accountID != cloudAccountID {
                if case .cloudConversation = page { page = .team }
                if cloudSheet?.id != "sign-in" { cloudSheet = nil }
                cloudError = nil
                archiving = nil
                deletingGroup = nil
                let account = cloudAccountID
                cloud.setAccount(account, api: account.map(state.makeCloudAPI(accountID:)))
            }
            await cloud.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: .live2DAvatarPublished)) { notification in
            guard let account = notification.object as? String, account == cloudAccountID else { return }
            Task { await cloud.refresh() }
        }
        .task(id: pendingPortraits) {
            guard !pendingPortraits.isEmpty else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
                await cloud.refresh()
            }
        }
        .sheet(item: $draft) { profile in
            AgentProfileEditor(profile: profile, onRemoteCreated: { selectPage(.remoteAgent($0.id)) })
        }
        .sheet(item: $editingRemote) { contact in
            AgentProfileEditor(profile: contact.profile, runtime: AgentRuntimeSelection(editing: contact))
        }
        .sheet(isPresented: $showsRemoteAccess) { AgentRemoteAccessView() }
        .sheet(item: $projectGroupSheet) { target in
            ProjectGroupView(projectID: target.projectID, projects: state.projects,
                             members: state.localGroupMembers + state.groupContacts,
                             groups: state.localGroups + state.cloudGroups,
                             creating: target.groupID == nil, opening: target.groupID, submit: state.performGroupCommand)
        }
        .alert("Open a project first", isPresented: $needsProject) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Open a project to create a group for its agents.")
        }
        .sheet(item: $cloudSheet) { sheet in cloudSheetContent(sheet) }
        .confirmationDialog(
            "Delete agent and its schedules, memory, and jobs?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            presenting: deleting
        ) { agent in
            Button("Delete \(agent.displayName)", role: .destructive) { delete(agent) }
        } message: { _ in
            Text("Its conversations stay in history and search.")
        }
    }

    @ViewBuilder
    private var pageContent: some View {
        if window.conversationOpening?.isWithinBenchmark == false {
            ConversationOpeningView()
        } else if window.agentHubEntryRequested {
            ProgressView()
        } else {
            selectedPage
        }
    }

    @ViewBuilder
    private var selectedPage: some View {
        switch selection.wrappedValue {
        case .conversations:
            AgentWorkspaceConversationView(sidebarVisible: $showsSidebar)
        case .team:
            AgentTeamOverview(
                sidebarVisible: $showsSidebar,
                onSelect: { selectPage(.agent($0)) },
                onNew: newAgent,
                cloud: cloudAPI == nil ? nil : cloud,
                onNewCloud: { cloudSheet = .newAgent },
                onNewGroup: { cloudSheet = .newGroup },
                onSignIn: { cloudSheet = .signIn },
                onSelectCloud: openCloudConversation,
                cloudAgent: managedAgent,
                onRetryAvatar: retryAvatar,
                onSelectGroup: { selectPage(.cloudConversation($0.id)) },
                localAgent: managedAgent,
                groupActions: groupActions,
                remoteAgents: remoteAgents
            )
        case .remoteAgent(let id):
            if let agent = remoteAgents.first(where: { $0.contact.id == id }) {
                RemoteAgentConversation(contact: agent.contact) { actions in
                    agent.header(sidebarVisible: $showsSidebar, actions: actions) { remotePage = $0 }
                }
                .sheet(item: $remotePage) { page in
                    NavigationStack {
                        Group {
                            if page == .apps {
                                DesktopAgentApps(owner: agent.contact.appOwner, runtime: agent.contact)
                            } else if page == .email {
                                LocalAgentMailboxView(id: agent.contact.mailboxID, name: agent.name, api: cloudAPI)
                                    .id(cloudAccountID)
                            }
                        }
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { remotePage = nil } } }
                    }
                    .frame(minWidth: 540, idealWidth: 620, minHeight: 480, idealHeight: 640, maxHeight: .infinity)
                }
                .id(id)
            } else {
                ContentUnavailableView("Agent Not Found", systemImage: "person.crop.circle.badge.questionmark")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .cloudConversation(let id):
            if let api = cloudAPI, let conversation = cloud.conversation(id) {
                AgentWorkspaceConversationView(
                    sidebarVisible: $showsSidebar,
                    cloud: DesktopCloudConversationContext(
                        conversation: conversation,
                        contacts: cloud.contacts,
                        directory: cloud,
                        api: api,
                        groupActions: groupActions(conversation),
                        onRefreshDirectory: { [account = cloudAccountID] in
                            if cloudAccountID == account { await cloud.refresh() }
                        },
                        onRevoke: { [account = cloudAccountID] in
                            guard cloudAccountID == account else { return }
                            removeCloudConversation(id)
                        },
                        onBack: { selectPage(.team) }
                    )
                )
                .id("\(cloudAccountID ?? "")-\(id)")
            } else {
                ContentUnavailableView {
                    Label("Conversation Unavailable", systemImage: "bubble.left.and.exclamationmark.bubble.right")
                } actions: {
                    Button("Back to Team") { selectPage(.team) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .agent(let id):
            if let agent = state.agentProfile(id: id) {
                AgentDetailView(
                    agent: agent, cloudAPI: cloudAPI, accountID: cloudAccountID,
                    sidebarVisible: $showsSidebar,
                    onEdit: { draft = agent },
                    onDelete: { deleting = agent }
                )
                .id(id)
            } else {
                ContentUnavailableView("Agent Not Found", systemImage: "person.crop.circle.badge.questionmark")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .sandboxes:
            VStack(spacing: 0) {
                AgentPageHeader(sidebarVisible: $showsSidebar) {
                    Label("Sandboxes", systemImage: "shippingbox")
                        .font(.system(size: ClaudeTheme.size(14), weight: .semibold))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                }
                ClaudeThemeDivider()
                if let api = cloudAPI {
                    FlowcySandboxesView(api: api)
                        .id(api.accountID)
                } else {
                    ContentUnavailableView {
                        Label("Sign In to Flowcy", systemImage: "shippingbox")
                    } actions: {
                        Button("Sign In") { cloudSheet = .signIn }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        case .schedules:
            VStack(spacing: 0) {
                AgentPageHeader(sidebarVisible: $showsSidebar) {
                    Label("Workspace Schedules", systemImage: "calendar.badge.clock")
                        .font(.system(size: ClaudeTheme.size(14), weight: .semibold))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                }
                ClaudeThemeDivider()
                ScheduledTasksView()
            }
        }
    }

    private var pendingPortraits: [String] {
        guard cloudAPI != nil else { return [] }
        return cloud.contacts.filter { ["queued", "generating"].contains($0.avatarStatus) }.map(\.id).sorted()
    }

    @ViewBuilder
    private func cloudSheetContent(_ sheet: CloudSheet) -> some View {
        if case .signIn = sheet {
            RxAuthSignInView(subtitle: "Sign in with rxlab to use Cloud Agents.")
        } else if let api = cloudAPI {
            switch sheet {
            case .newAgent:
                CloudAgentProfileEditor(agent: nil, api: api, onSaved: { await cloud.refresh() },
                                        onCreated: { [account = cloudAccountID] agent in
                    if account == cloudAccountID { cloudSheet = .setup(agent) }
                })
            case .setup(let agent):
                CloudAgentSetupView(agent: agent, api: api, onUpdated: { await cloud.refresh() })
            case .edit(let contact):
                CloudAgentProfileEditor(agent: contact, api: api, onSaved: { await cloud.refresh() })
            case .newGroup:
                DesktopCloudGroupEditor(contacts: cloud.contacts, api: api) { [account = cloudAccountID] group in
                    guard cloudAccountID == account else { return }
                    cloud.replace(group)
                    selectPage(.cloudConversation(group.id))
                }
            case .renameGroup(let group):
                CloudGroupRenameSheet(name: group.title ?? "") { [account = cloudAccountID] title in
                    let updated = try await api.renameGroup(conversationId: group.id, title: title)
                    if cloudAccountID == account { cloud.replace(updated) }
                }
            case .editGroupMembers(let group):
                DesktopCloudGroupEditor(contacts: cloud.contacts, api: api, group: group) { [account = cloudAccountID] updated in
                    if cloudAccountID == account { cloud.replace(updated) }
                }
            case .signIn:
                EmptyView()
            }
        }
    }

    private func managedAgent(_ agent: AgentProfile) -> LocalAgent {
        var operations = AgentOperations()
        operations.register(.chat) { selectPage(.agent(agent.id)) }
        operations.register(.editAgent) { draft = agent }
        operations.register(.deleteAgent) { deleting = agent }
        return agent.managedAgent(operations: operations)
    }

    private func managedAgent(_ contact: CloudAgentContact, api: CloudAgentClient) -> CloudAgent {
        var operations = AgentOperations()
        operations.register(.chat) { openCloudConversation(contact) }
        operations.register(.editAgent) { cloudSheet = .edit(contact) }
        operations.register(.archiveAgent, enabled: status == nil) { archiving = contact }
        return contact.managedAgent(api: api, operations: operations)
    }

    private func groupActions(_ group: CloudConversation) -> DesktopCloudGroupActions {
        DesktopCloudGroupActions(
            rename: { cloudSheet = .renameGroup(group) },
            editMembers: { cloudSheet = .editGroupMembers(group) },
            delete: { deletingGroup = group }
        )
    }

    private func archive(_ contact: CloudAgentContact) {
        guard let api = cloudAPI, contact.allows(.archiveAgent), status == nil else { return }
        let account = cloudAccountID
        status = String(localized: "Archiving agent…")
        Task {
            defer { status = nil }
            do {
                try await api.deleteAgent(agentId: contact.id)
                guard cloudAccountID == account else { return }
                if let conversation = cloud.existingDirectConversation(for: contact),
                   page == .cloudConversation(conversation.id) { selectPage(.team) }
                await cloud.refresh()
            } catch {
                if cloudAccountID == account { cloudError = error.localizedDescription }
            }
        }
    }

    private func deleteGroup(_ group: CloudConversation) {
        guard let api = cloudAPI, status == nil else { return }
        let account = cloudAccountID
        status = String(localized: "Deleting group…")
        Task {
            defer { status = nil }
            do {
                try await api.deleteGroup(conversationId: group.id)
                if cloudAccountID == account { removeCloudConversation(group.id) }
            } catch {
                if cloudAccountID == account { cloudError = error.localizedDescription }
            }
        }
    }

    private func removeCloudConversation(_ id: String) {
        cloud.removeConversation(id)
        if page == .cloudConversation(id) { selectPage(.team) }
    }

    private func openProjectGroup(_ group: ProjectGroup?) {
        let current = state.projects.first { $0.id == window.selectedProject?.id }
        guard let projectID = group?.projectID ?? current?.id ?? state.projects.first?.id else {
            if cloudAPI != nil { cloudSheet = .newGroup } else { needsProject = true }
            return
        }
        projectGroupSheet = GroupDestination(projectID: projectID, groupID: group?.id)
    }

    private func openCloudConversation(_ contact: CloudAgentContact) {
        if let existing = cloud.existingDirectConversation(for: contact) {
            selectPage(.cloudConversation(existing.id))
            return
        }
        let account = cloudAccountID
        Task {
            do {
                guard let conversation = try await cloud.directConversation(for: contact),
                      cloudAccountID == account else { return }
                selectPage(.cloudConversation(conversation.id))
            } catch {
                if cloudAccountID == account { cloudError = error.localizedDescription }
            }
        }
    }

    private func retryAvatar(_ contact: CloudAgentContact) {
        let account = cloudAccountID
        Task {
            do { try await cloud.retryAvatar(for: contact) }
            catch { if cloudAccountID == account { cloudError = error.localizedDescription } }
        }
    }

    private func restoreEntryPage() {
        guard window.agentHubEntryRequested, state.agentHubLoaded || AppSupport.isUnitTesting else { return }
        let saved = state.workspaceDefaults.string(for: Self.lastOpenedAgentKey)
        if state.agentProfiles.isEmpty && !state.isSignedIn && RemoteAgents.machines.isEmpty {
            selectPage(.conversations)
        } else if let saved, let id = UUID(uuidString: saved), state.agentProfile(id: id) != nil {
            selectPage(.agent(id))
        } else if let saved, RemoteAgents.contacts.contains(where: { $0.id == saved }) {
            selectPage(.remoteAgent(saved))
        } else {
            selectPage(.team)
        }
    }

    private func selectPage(_ destination: AgentHubPage) {
        window.agentHubEntryRequested = false
        if destination == .conversations {
            state.openWorkspaceConversations(in: window)
        } else {
            window.cancelSessionSwitchTask()
            window.showsWorkspaceConversation = false
            showPage(destination)
        }
    }

    private func showPage(_ destination: AgentHubPage) {
        page = destination
        if case .agent(let id) = destination {
            state.workspaceDefaults.set(id.uuidString, for: Self.lastOpenedAgentKey)
        } else if case .remoteAgent(let id) = destination {
            state.workspaceDefaults.set(id, for: Self.lastOpenedAgentKey)
        }
    }

    /// Follows the window when a notification, search or the phone opens an agent's thread.
    private func syncPageWithWindow() {
        guard !window.agentHubEntryRequested, !window.showsWorkspaceConversation,
              let projectId = window.selectedProject?.id,
              let owner = state.agentOwning(projectId: projectId) else { return }
        showPage(.agent(owner.agent.id))
    }

    private func newAgent() {
        let count = state.agentProfiles.count
        draft = AgentProfile(
            name: "",
            colorHex: AgentProfile.palette[count % AgentProfile.palette.count],
            petLookId: PetLook.builtins[count % PetLook.builtins.count].id
        )
    }

    private func delete(_ agent: AgentProfile) {
        deleting = nil
        status = String(localized: "Deleting \(agent.displayName)…")
        Task {
            await state.deleteAgent(id: agent.id)
            status = String(localized: "Agent deleted")
            try? await Task.sleep(for: .seconds(1.2))
            status = nil
        }
    }
}

enum AgentHubPage: Hashable {
    case team
    case conversations
    case agent(UUID)
    case remoteAgent(String)
    case cloudConversation(String)
    case schedules
    case sandboxes
}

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
    private func withActions(_ actions: RemoteAgentChatActions?, show: @escaping (AgentCapacity) -> Void) -> Self {
        guard let actions, contact.canChat else { return self }
        var agent = self
        agent.operations.register(.voiceChat, enabled: actions.canCall, perform: actions.call)
        agent.operations.register(.activity, perform: actions.history)
        agent.operations.register(.apps) { show(.apps) }
        agent.operations.register(.email) { show(.email) }
        if let subagents = actions.subagents { agent.operations.register(.subagents, perform: subagents) }
        if let memory = actions.memory { agent.operations.register(.memory, perform: memory) }
        if let schedules = actions.schedules { agent.operations.register(.schedules, perform: schedules) }
        if let hooks = actions.hooks { agent.operations.register(.events, perform: hooks) }
        return agent
    }

    @ViewBuilder
    func header(sidebarVisible: Binding<Bool>, actions: RemoteAgentChatActions?,
                show: @escaping (AgentCapacity) -> Void = { _ in }) -> some View {
        let activity = actions?.activity ?? .idle
        DesktopAgentHeader(agent: withActions(actions, show: show), sidebarVisible: sidebarVisible,
                           subtitle: contact.modelLine, pose: activity.avatarPose, tint: contact.tint,
                           status: activity.avatarStatus, reconnecting: !contact.isConnected,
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
}

enum AgentHubLayout {
    /// Shared by the sidebar and page headers so their dividers line up.
    static let headerHeight: CGFloat = 52
}

/// The top bar of an Agents page, with the sidebar toggle.
struct AgentPageHeader<Content: View, Trailing: View>: View {
    @Binding var sidebarVisible: Bool
    @ViewBuilder var content: Content
    @ViewBuilder var trailing: Trailing

    init(
        sidebarVisible: Binding<Bool>,
        @ViewBuilder content: () -> Content,
        @ViewBuilder trailing: () -> Trailing = { EmptyView() }
    ) {
        _sidebarVisible = sidebarVisible
        self.content = content()
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 12) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { sidebarVisible.toggle() }
            } label: {
                Image(systemName: "sidebar.left")
                    .font(.system(size: ClaudeTheme.size(14)))
                    .foregroundStyle(ClaudeTheme.textSecondary)
            }
            .buttonStyle(.borderless)
            .help(sidebarVisible ? "Hide agents sidebar" : "Show agents sidebar")
            .accessibilityIdentifier("agent-hub-sidebar-toggle")
            content
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 14)
        .frame(height: AgentHubLayout.headerHeight)
    }
}

extension AppState {
    func makeCloudAPI(accountID: String) -> CloudAgentClient {
        if let cloudAgentClient, cloudAgentClient.accountID == accountID { return cloudAgentClient }
        let auth = rxAuth
        let client = CloudAgentClient(accountID: accountID) { forceRefresh in
            guard await MainActor.run(body: { auth.isAuthenticated && auth.user?.id == accountID }) else { return nil }
            let token = await auth.accessToken(forceRefresh: forceRefresh)
            guard await MainActor.run(body: { auth.isAuthenticated && auth.user?.id == accountID }) else { return nil }
            return token
        }
        cloudAgentClient = client
        return client
    }
}

extension View {
    func desktopRemoteAgentViews() -> some View {
        remoteAgentAvatar { $0.desktopAvatar }
            .remoteAgentEditor { contact in
                AgentProfileEditor(profile: contact.profile, runtime: AgentRuntimeSelection(editing: contact))
            }
    }
}
