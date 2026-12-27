import RxAuthSwift
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

private enum FlowcyTab: Hashable { case tasks, projects, settings, agent }

struct RootView: View {
    @Binding var pairingURL: URL?
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(MobileCloudState.self) private var cloud
    @EnvironmentObject private var state: MobileAppState
    @State private var tools = FlowcyToolsState()
    @State private var agent = FlowcyAgentState()
    @AppStorage("flowcy.appearance") private var appearance = "system"
    @State private var selected: FlowcyTab = .tasks
    @State private var agentChatPath = NavigationPath()
    @State private var showingRemote = false
    @State private var showingPairing = false
    @State private var pairedRuntime: OnboardingView.PairedRuntime?
    @State private var selectedRuntime: RemoteAgents.Machine?

    var body: some View {
        Group {
            if UITestSupport.isActive && !ProcessInfo.processInfo.arguments.contains("-uitest-flowcy") {
                RemoteWorkspaceView()
            } else if cloud.isRestoring {
                MobileRestoringSessionView()
            } else if cloud.isSignedIn {
                // Stays mounted under the remote cover so closing it returns
                // to the same tab, board, and pushed screens.
                dashboard
            } else {
                MobileSignInView()
            }
        }
        .preferredColorScheme(appearance == "dark" ? .dark : appearance == "light" ? .light : nil)
        .environment(tools)
        .task(id: cloud.accountID) {
            agent.restore(accountID: cloud.isSignedIn ? cloud.accountID : nil)
            if cloud.isSignedIn {
                state.usesCloudTasks = true
                if state.pendingDeepLink != nil && state.isPaired { openLinkedThread() }
            }
        }
        .onChange(of: cloud.accountID) {
            agentChatPath = NavigationPath()
            agent.restore(accountID: cloud.isSignedIn ? cloud.accountID : nil)
        }
        .onReceive(NotificationCenter.default.publisher(for: .rxAuthSessionExpired)) { _ in
            Task {
                // Legacy feature services also emit this after a service-specific 401.
                // Only end the account session once RxAuth has rejected it; a nil
                // token can also mean the auth server was briefly unreachable.
                guard !cloud.auth.isAuthenticated else { return }
                await cloud.signOut(requiresPushRemoval: false)
            }
        }
        .onChange(of: cloud.isSignedIn) { _, signedIn in
            if !signedIn {
                agent.restore(accountID: nil)
                agentChatPath = NavigationPath()
                showingRemote = false
                selectedRuntime = nil
                showingPairing = false
                state.clearCloudTasks()
                Task { await tools.signOut() }
            }
        }
        .onChange(of: state.isPaired) { _, paired in
            if paired && cloud.isSignedIn && !showingPairing { openRemote() }
        }
        .onChange(of: state.pendingPermission?.id) { _, request in
            if request != nil && cloud.isSignedIn && state.isPaired { openRemote() }
        }
        .onChange(of: cloud.isSignedIn && !cloud.isRestoring ? state.pendingPush : nil, initial: true) { _, push in
            guard let push else { return }
            state.pendingPush = nil
            switch push {
            case .pairedAgent(let id):
                openAgent(selection: id.uuidString)
            case .cloudAgent(let id):
                openAgent(selection: MobileAssistantView.cloudAgentSelection(id: id, accountID: cloud.accountID))
            case .thread(let sessionID, let projectID):
                state.openThreadFromNotification(sessionID: sessionID, projectID: projectID)
            case .flowcy(let destination):
                cloud.pendingNotification = destination
            }
        }
        .onChange(of: state.pendingDeepLink) { _, link in
            if let link, cloud.isSignedIn, state.isPaired || link.opensRemoteWorkspace { openLinkedThread() }
        }
        .sheet(item: Binding(get: {
            cloud.isSignedIn && !showingRemote && !showingPairing && selectedRuntime == nil ? cloud.pendingNotification : nil
        }, set: { if $0 == nil { cloud.pendingNotification = nil } })) { destination in
            FlowcyPushDestinationView(destination: destination, onOpenChat: { sessionID in
                cloud.pendingNotification = nil
                state.openThreadFromNotification(sessionID: sessionID, projectID: nil)
                openRemote()
            }).mobileSheetPresentation()
        }
        .onChange(of: cloud.pendingNotification) { _, destination in
            if destination != nil {
                selected = .settings
                showingPairing = false
                selectedRuntime = nil
                if showingRemote { state.usesCloudTasks = true; showingRemote = false }
            }
        }
        .onChange(of: pairingURL, initial: true) { _, url in
            guard url != nil else { return }
            if showingRemote || selectedRuntime != nil {
                showingRemote = false
                selectedRuntime = nil
            } else {
                showingPairing = true
            }
        }
        .sheet(isPresented: $showingPairing, onDismiss: finishPairing) {
            NavigationStack {
                OnboardingView(showsCancelButton: true, pairingURL: $pairingURL) { paired in
                    pairedRuntime = paired
                    showingPairing = false
                }
                .navigationBarTitleDisplayMode(.inline)
            }
            .mobileSheetPresentation()
        }
        .fullScreenCover(item: $selectedRuntime, onDismiss: {
            if pairingURL != nil { showingPairing = true }
        }) { RemoteRuntimeWorkspace($0) }
        .fullScreenCover(isPresented: $showingRemote, onDismiss: {
            state.usesCloudTasks = true
            if pairingURL != nil { showingPairing = true }
        }) {
            RemoteWorkspaceView()
                .environment(\.closeRemoteWorkspace, {
                    state.usesCloudTasks = true
                    showingRemote = false
                })
        }
        .macScreenViewer(isPresented: $state.showingAgentScreen, state: state)
        .mobileRuntimeAgentViews()
        .environment(agent)
    }

    private var dashboard: some View {
        TabView(selection: $selected) {
            Tab("Tasks", systemImage: "checklist", value: FlowcyTab.tasks) {
                NavigationStack {
                    MobileTasksDashboardView(onOpenChat: { _ in openRemote() })
                        .toolbar { FlowcyRemoteToolbar() }
                }
            }
            Tab("Projects", systemImage: "square.grid.2x2", value: FlowcyTab.projects) {
                FlowcyProjectsView()
            }
            Tab("Settings", systemImage: "gear", value: FlowcyTab.settings) {
                FlowcySettingsView()
            }
            if #available(iOS 27.0, *) {
                Tab("Agent", systemImage: "sparkles", value: FlowcyTab.agent, role: .prominent) { agentContent }
            } else {
                Tab("Agent", systemImage: "sparkles", value: FlowcyTab.agent) { agentContent }
            }
        }
        .environment(\.flowcyRemoteActions, FlowcyRemoteActions(
            connect: { showingPairing = true }, open: openRemote,
            openRuntime: { selectedRuntime = $0 }, showInSidebar: sizeClass == .compact))
        // The remote workspace switches the shared task store to the desktop.
        // The covered cloud views must not reload or alert against that data.
        .environment(\.isTaskSyncSuspended, showingRemote)
        .mobileVoiceCallPresentation(isVisible: !showingRemote && selectedRuntime == nil)
        .onChange(of: selected) { _, _ in MobileHaptics.buttonTap() }
    }

    /// Cloud conversations and paired Mac agents share this navigation stack.
    private var agentContent: some View {
        NavigationStack(path: $agentChatPath) {
            MobileAssistantView(onPair: { showingPairing = true }, onOpenRemote: openRemote)
                .id(agent.activeAccountID)
                .navigationDestination(for: String.self) { MobileChatView(sessionID: $0) }
        }
        .environment(\.showsTranscriptMessageSlider, false)
        .environment(\.isAgentConversation, true)
        .environment(\.mobileAgentTabActivity, MobileAgentTabActivity(
            isVisible: selected == .agent && agentChatPath.isEmpty && !showingRemote && selectedRuntime == nil
                && !showingPairing && !state.showingAgentScreen,
            account: cloud.isSigningOut ? nil : cloud.accountID
        ))
        .environment(\.openURL, OpenURLAction { url in
            state.openLinkedThread(url) ? .handled : .systemAction
        })
    }

    /// The assistant resolves this selection when its directory arrives, even
    /// if the notification preceded the first snapshot from the Mac.
    private func openAgent(selection: String) {
        state.pendingDeepLink = nil
        cloud.pendingNotification = nil
        showingPairing = false
        showingRemote = false
        selectedRuntime = nil
        UserDefaults.standard.set(selection, forKey: MobileAssistantView.selectionKey)
        agentChatPath = NavigationPath()
        selected = .agent
    }

    /// Explicit thread links may still push a secondary conversation.
    private func openLinkedThread() {
        guard let link = state.pendingDeepLink,
              !link.opensRemoteWorkspace,
              let agent = state.agentHub.agents.first(where: {
                  (link.projectID.map($0.profile.owns(projectId:)) ?? false) || $0.primarySessionId == link.sessionID
              }) else {
            openRemote()
            return
        }
        openAgent(selection: agent.id.uuidString)
        if agent.primarySessionId != link.sessionID { agentChatPath.append(link.sessionID) }
    }

    private func openRemote() {
        guard state.isPaired else { showingPairing = true; return }
        state.usesCloudTasks = false
        showingRemote = true
    }

    private func finishPairing() {
        pairingURL = nil
        defer { pairedRuntime = nil }
        switch pairedRuntime {
        case .mac: openRemote()
        case .remote(let machine): selectedRuntime = machine
        case nil: break
        }
    }
}

extension View {
    /// The Agents tab and the runtime workspace both present these same app views.
    func mobileRuntimeAgentViews() -> some View {
        remoteAgentEditor { contact in
            MobileAgentEditorSheet(
                draft: .init(profile: contact.profile, isNew: false),
                runtime: AgentRuntimeSelection(editing: contact)
            ) { _ in }
            .mobileSheetPresentation([.large])
        }
        .remoteAgentAvatar { $0.mobileAvatar }
        .remoteAgentIntroduction { contact in
            MobileAgentIntroduction(profile: contact.profile, modelLabel: contact.modelLine,
                                    greeting: "Say hello to start the conversation.") {
                RemoteAgentAvatar(contact: contact, size: 72)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            }
        }
        .remoteAgentComposer { input in
            MobileInputBar(
                text: input.text, isStreaming: input.isStreaming, onSend: input.send, onStop: input.stop,
                prompt: String(localized: "Message…"), clearsTextOnSend: false,
                messageHistory: input.history, sendEnabled: input.canSend
            )
        }
    }
}

struct FlowcyRemoteActions {
    var connect: @MainActor () -> Void
    var open: @MainActor () -> Void
    var openRuntime: @MainActor (RemoteAgents.Machine) -> Void
    var showInSidebar: Bool
}

struct MobileAgentTabActivity {
    let isVisible: Bool
    let account: String?
}

extension EnvironmentValues {
    @Entry var flowcyRemoteActions: FlowcyRemoteActions?
    @Entry var mobileAgentTabActivity: MobileAgentTabActivity?
    /// True while these task views are covered by a workspace that reads a
    /// different task source. They keep their navigation but stop loading.
    @Entry var isTaskSyncSuspended = false
}

/// Attach to navigation column content so SwiftUI keeps the menu when columns collapse.
struct FlowcyRemoteToolbar: ToolbarContent {
    var compactOnly = false
    @State private var showingPairedComputers = false
    @Environment(\.flowcyRemoteActions) private var actions
    @EnvironmentObject private var state: MobileAppState

    var body: some ToolbarContent {
        if let actions, !compactOnly || actions.showInSidebar {
            ToolbarItem(placement: .topBarTrailing) {
                MobileActionMenu {
                    Button("Pair Runtime", systemImage: "plus") {
                        MobileHaptics.buttonTap()
                        actions.connect()
                    }
                    Button("Manage Paired Runtimes", systemImage: "desktopcomputer") {
                        MobileHaptics.buttonTap()
                        showingPairedComputers = true
                    }
                    if !state.pairedDesktops.isEmpty || !RemoteAgents.machines.isEmpty { Divider() }
                    ForEach(state.pairedDesktops) { desktop in
                        Button(desktop.displayName, systemImage: "desktopcomputer") {
                            MobileHaptics.buttonTap()
                            Task {
                                await state.switchPairedDesktop(desktop)
                                actions.open()
                            }
                        }
                    }
                    ForEach(RemoteAgents.machines) { machine in
                        Button(machine.name, systemImage: "server.rack") {
                            MobileHaptics.buttonTap()
                            actions.openRuntime(machine)
                        }
                        .accessibilityIdentifier("select-paired-runtime-\(machine.id)")
                    }
                } label: { Label("Remote Workspace", systemImage: "desktopcomputer") }
                .stableMenu(for: state.pairedDesktops.map(\.id), state.pairedDesktops.map(\.displayName),
                            RemoteAgents.machines.map(\.id), RemoteAgents.machines.map(\.name))
                .accessibilityIdentifier("flowcy-remote-menu")
                .sheet(isPresented: $showingPairedComputers) {
                    MobilePairedComputersView()
                        .mobileSheetPresentation()
                }
            }
        }
    }
}

private enum FlowcySetting: String, CaseIterable, Identifiable {
    case integrations = "Integrations", automation = "Automation", usage = "Usage", account = "Account"
    case sandboxes = "Sandboxes"
    var id: Self { self }

    var symbol: String {
        switch self {
        case .integrations: "point.3.connected.trianglepath.dotted"
        case .automation: "bolt"
        case .usage: "chart.bar.xaxis"
        case .sandboxes: "shippingbox"
        case .account: "person.crop.circle"
        }
    }

    @ViewBuilder var destination: some View {
        switch self {
        case .integrations: FlowcyIntegrationsView()
        case .usage: FlowcyUsageView()
        case .sandboxes: MobileFlowcySandboxesView()
        case .automation: MobileAutomationView()
        case .account: FlowcyAccountView()
        }
    }
}

private struct MobileFlowcySandboxesView: View {
    @Environment(MobileCloudState.self) private var cloud

    var body: some View {
        if let accountID = cloud.accountID {
            FlowcySandboxesView(
                api: FlowcyAgentState.accountCloudTransport(accountID),
                tap: { MobileHaptics.buttonTap() },
                outcome: { success in
                    if success { MobileHaptics.connected() }
                    else { MobileHaptics.connectionError() }
                }
            )
            .id(accountID)
        }
    }
}

private struct FlowcyIntegrationsView: View {
    var body: some View {
        List {
            NavigationLink { FlowcyNotificationsView() } label: {
                Label("Notifications", systemImage: "bell")
            }
            NavigationLink { FlowcyWebhooksView() } label: {
                Label("Webhooks", systemImage: "arrow.triangle.branch")
            }
            NavigationLink { MobileRepoSetupView() } label: {
                Label("Repository Setup", systemImage: "shippingbox")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Integrations")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct FlowcySettingsView: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(MobileCloudState.self) private var cloud
    @State private var selection: FlowcySetting?
    @State private var preferredColumn: NavigationSplitViewColumn = .sidebar

    var body: some View {
        NavigationSplitView(preferredCompactColumn: $preferredColumn) {
            List(selection: $selection) {
                Section("Features") {
                    ForEach(FlowcySetting.allCases.filter { $0 != .account }) { setting in
                        NavigationLink(value: setting) {
                            Label(setting.rawValue, systemImage: setting.symbol)
                        }
                        .listRowSeparator(.hidden)
                    }
                    if sizeClass == .compact {
                        NavigationLink(value: FlowcySetting.account) {
                            Label("Account & General", systemImage: "person.crop.circle")
                        }
                        .listRowSeparator(.hidden)
                        .accessibilityIdentifier("flowcy-settings-account")
                        .accessibilityValue("Settings menu item")
                    }
                }
                .listSectionSeparator(.hidden)
            }
            .listStyle(.insetGrouped)
            .safeAreaInset(edge: .bottom) {
                if sizeClass == .regular {
                    Button {
                        selection = .account
                        preferredColumn = .detail
                        MobileHaptics.buttonTap()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "person.crop.circle.fill")
                                .font(.largeTitle)
                                .foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(cloud.auth.user?.email ?? "RxLab account")
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                Text("Account & General").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        }
                        .padding(14)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("flowcy-settings-account")
                    .accessibilityValue("Pinned account button")
                    .padding()
                }
            }
            .navigationTitle("Settings")
            .toolbar { FlowcyRemoteToolbar(compactOnly: true) }
            .navigationSplitViewColumnWidth(min: 220, ideal: 280, max: 340)
        } detail: {
            NavigationStack {
                Group {
                    if let selection {
                        selection.destination.id(selection)
                    } else {
                        ContentUnavailableView("Select a Setting", systemImage: "gear",
                                               description: Text("Choose a setting from the sidebar."))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .toolbar { FlowcyRemoteToolbar() }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: selection) { _, _ in MobileHaptics.buttonTap() }
    }
}

private struct FlowcyAccountView: View {
    @Environment(MobileCloudState.self) private var cloud
    @AppStorage("flowcy.appearance") private var appearance = "system"
    @State private var confirmingSignOut = false
    @State private var signingOut = false
    @State private var signOutError: String?
    var body: some View {
        Form {
            Section("Signed In") {
                Label(cloud.auth.user?.email ?? "RxLab account", systemImage: "person.crop.circle")
                    .textSelection(.enabled)
            }
            Section("General") {
                Picker("Appearance", selection: $appearance) {
                    Text("System").tag("system")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }
                .onChange(of: appearance) { _, _ in MobileHaptics.buttonTap() }
                LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
            }
            Section {
                Button("Sign Out", role: .destructive) { confirmingSignOut = true; MobileHaptics.buttonTap() }
                    .disabled(signingOut)
            }
        }
        .navigationTitle("Account")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Sign out of Flowcy?", isPresented: $confirmingSignOut, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) {
                signingOut = true
                Task {
                    await cloud.signOut()
                    signingOut = false
                    if cloud.isSignedIn { signOutError = cloud.error; MobileHaptics.connectionError() }
                    else { MobileHaptics.connected() }
                }
            }
        }
        .alert("Could Not Sign Out", isPresented: Binding(get: { signOutError != nil }, set: { if !$0 { signOutError = nil } })) {
            Button("OK") { signOutError = nil }
        } message: { Text(signOutError ?? "") }
        .overlay { if signingOut { ProgressView("Signing out…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16)) } }
    }
}
