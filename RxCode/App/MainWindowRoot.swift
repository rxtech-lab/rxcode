import RxCodeChatKit
import RxCodeCore
import SwiftUI

struct MainWindowRoot: View {
    @Environment(\.openWindow) private var openWindow
    let workspaceManager: WorkspaceManager
    let workspaceID: String
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var windowState = WindowState()
    @State private var chatBridge = ChatBridge()
    @State private var browserLink: FlowcySetupLink?
    @State private var runtimeInvitation: RuntimePairingLink?
    @State private var missingRepository: String?
    @State private var pendingBrowserURLs: [URL] = []

    private var appState: AppState { workspaceManager.appState(for: workspaceID) }

    var body: some View {
        ZStack {
            if appState.isInitialized, windowState.isInitialized {
                MainView()
                    .environment(workspaceManager)
                    .environment(chatBridge)
                    .modifier(WorkspaceBrowserHost(appState: appState, windowState: windowState,
                                                   pendingBrowserURLs: $pendingBrowserURLs))
                    .generatedVideoSheet(windowState)
                    .runtimeRepairTools()
                    .environment(\.runtimeSkillSources, appState.marketplaceCustomSources)
                    .environment(\.runtimeMacInventory, RuntimeMacInventory(app: appState))
                    .environment(appState)
                    .environment(windowState)
                    .localStudioSettingsSheet(windowState, appState: appState)
                    .transition(.opacity)
            } else {
                LoadingView()
                    .transition(.opacity)
            }
        }
        // Keep external chat links in the frontmost workspace and widget links
        // in the workspace named by the widget.
        .handlesExternalEvents(
            preferring: preferredExternalEvents,
            allowing: ["*"]
        )
        .alert("Project not found", isPresented: Binding(
            get: { missingRepository != nil }, set: { if !$0 { missingRepository = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Add a local checkout of \(missingRepository ?? "") to Flowcy, then open the link again.")
        }
        .modifier(CIFixConfirmationPresenter(appState: appState))
        .browserLinkSheet($browserLink, appState: appState)
        .sheet(item: $runtimeInvitation) { RuntimePairingSheet($0) }
        .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
            if let url = activity.webpageURL, let invitation = RuntimePairingLink(url) {
                runtimeInvitation = invitation
            }
        }
        .onOpenURL { url in
            if let link = FlowcySetupLink(url) {
                if browserLink == nil { browserLink = link }
                return
            }
            if let invitation = RuntimePairingLink(url) {
                runtimeInvitation = invitation
                return
            }
            if let link = ProjectChatLink(url) {
                Task {
                    await appState.initialize()
                    guard let destination = await workspaceManager.chatDestination(for: link, preferredID: workspaceID) else {
                        missingRepository = link.repository
                        return
                    }
                    let target = workspaceManager.appState(for: destination.workspaceID)
                    target.desktopChatDraft = destination.draft
                    if destination.workspaceID == workspaceID {
                        target.consumeProjectChatDraft(in: windowState)
                    } else {
                        openWindow(id: "workspace-window", value: WorkspaceWindowValue(workspaceID: destination.workspaceID))
                    }
                }
                return
            }
            if let link = ThreadDeepLink(url) {
                appState.openConversation(.thread(id: link.sessionID, projectID: link.projectID), in: windowState)
                return
            }
            if let request = LocalModelSheetRequest.parse(url) {
                appState.localModelSheetRequest = request
                return
            }
            if url.scheme == "flowcy", url.host == "widget",
               let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let targetID = components.queryItems?.first(where: { $0.name == "workspace" })?.value,
               workspaceManager.workspaces.contains(where: { $0.id == targetID }) {
                let target = workspaceManager.appState(for: targetID)
                target.desktopWidgetNavigationURL = url
                if targetID == workspaceID {
                    consumeDesktopWidgetNavigation()
                } else {
                    openWindow(id: "workspace-window", value: WorkspaceWindowValue(workspaceID: targetID))
                }
                return
            }
            if let docs = DocsDeepLink.parse(url), docs.action == .setup {
                appState.docsSetupRequest = DocsSetupRequest(repoFullName: docs.repoFullName)
            } else if let release = ReleaseDeepLink.parse(url), release.action == .setup {
                appState.releaseSetupRequest = ReleaseSetupRequest(repoFullName: release.repoFullName)
            } else if let request = SecretsDeepLink.parse(url) {
                appState.secretsSetupRequest = request
            } else if let request = CIUpdateDeepLink.parse(url) {
                appState.ciSetupRequest = request
            } else if WorkspaceBrowser.isWebURL(url) {
                pendingBrowserURLs.append(url)
            }
        }
        .onChange(of: appState.desktopChatDraft) { _, _ in
            appState.consumeProjectChatDraft(in: windowState)
        }
        .onChange(of: appState.desktopWidgetNavigationURL) { _, _ in
            consumeDesktopWidgetNavigation()
        }
        .onChange(of: appState.desktopThreadNotification, initial: true) { _, link in
            guard let link else { return }
            appState.desktopThreadNotification = nil
            appState.handleNotificationTap(projectId: link.projectID, sessionId: link.sessionID, mainWindow: windowState)
        }
        .animation(.easeInOut(duration: 0.3), value: appState.isInitialized)
        .onAppear {
            workspaceManager.markFrontmost(workspaceID)
            NotificationService.shared.handleThreadLinks(routeThreadNotification)
        }
        .onChange(of: controlActiveState) { _, state in
            if state == .key { workspaceManager.markFrontmost(workspaceID) }
        }
        .task {
            guard !windowState.isInitialized else { return }
            await appState.initialize()
            guard !Task.isCancelled else { return }
            appState.setupChatBridge(chatBridge, for: windowState)
            await appState.initializeWindow(windowState)
            consumeDesktopWidgetNavigation()
            appState.consumeProjectChatDraft(in: windowState)
            if !AppSupport.isUnitTesting {
                await NotificationService.shared.requestAuthorizationIfNeeded()
            }
        }
    }

    private var preferredExternalEvents: Set<String> {
        var events: Set<String> = [
            "flowcy://widget/tasks?workspace=\(workspaceID)",
            "flowcy://widget/usage?workspace=\(workspaceID)",
        ]
        if workspaceManager.frontmostWorkspaceID == workspaceID {
            events.formUnion(["flowcy://chat", "flowcy://thread", "flowcy://setup", "http://", "https://"])
        }
        return events
    }

    private func consumeDesktopWidgetNavigation() {
        guard windowState.isInitialized, let url = appState.desktopWidgetNavigationURL else { return }
        appState.desktopWidgetNavigationURL = nil
        _ = appState.handleDesktopWidgetURL(url, in: windowState)
    }

    private func routeThreadNotification(_ link: ThreadNotificationLink) {
        let workspace: String
        if let requested = link.workspaceID {
            guard workspaceManager.workspaces.contains(where: { $0.id == requested }) else { return }
            workspace = requested
        } else {
            workspace = workspaceManager.loadedAppStates.first(where: {
                $0.threadStore.fetch(id: link.sessionID)?.projectId == link.projectID
            })?.activeWorkspace.id ?? workspaceManager.frontmostWorkspaceID
        }
        workspaceManager.appState(for: workspace).desktopThreadNotification = link
        openWindow(id: "workspace-window", value: WorkspaceWindowValue(workspaceID: workspace))
    }
}

private struct CIFixConfirmationPresenter: ViewModifier {
    let appState: AppState
    @Environment(\.controlActiveState) private var activeState
    @State private var presented: CIFixConfirmation?

    func body(content: Content) -> some View {
        content
            .onChange(of: appState.ciFixConfirmations.first?.id, initial: true) { _, id in
                if presented?.id != id { presented = nil }
                if activeState == .key { presented = appState.ciFixConfirmations.first }
            }
            .onChange(of: activeState) { _, state in
                if state == .key { presented = appState.ciFixConfirmations.first }
            }
            .alert(item: $presented) { request in
                let workflows = request.workflows.joined(separator: ", ")
                let detail = workflows.isEmpty ? "" : "\n\n\(workflows)"
                return Alert(
                    title: Text("Start a CI fix thread?"),
                    message: Text("CI failed on \(request.branch) in \(request.projectName). Start a thread with the project’s default agent?\(detail)"),
                    primaryButton: .default(Text("Start Fix")) { appState.resolveCIFix(request, approved: true) },
                    secondaryButton: .cancel(Text("Skip")) { appState.resolveCIFix(request, approved: false) }
                )
            }
    }
}
