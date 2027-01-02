import RxCodeCore
import SwiftUI

/// Owns the window's browser tabs and preview source. Workspace windows show
/// both in the right inspector; single-purpose chat and route windows have no
/// inspector, so they present the browser in a sheet instead.
struct WorkspaceBrowserHost: ViewModifier {
    let appState: AppState
    let windowState: WindowState
    let opensLinksInSheet: Bool
    @State private var design: WorkspaceDesignSession
    @State private var browserLink: FlowcySetupLink?
    @State private var showsSheet = false
    @Binding private var pendingBrowserURLs: [URL]

    init(appState: AppState, windowState: WindowState, browserSheetID: UUID? = nil,
         pendingBrowserURLs: Binding<[URL]> = .constant([])) {
        self.appState = appState
        self.windowState = windowState
        _pendingBrowserURLs = pendingBrowserURLs
        opensLinksInSheet = browserSheetID != nil
        _design = State(initialValue: WorkspaceDesignSession(window: windowState, defaults: appState.workspaceDefaults,
                                                             browserSheetID: browserSheetID))
    }

    func body(content: Content) -> some View {
        content
            .environment(\.openURL, workspaceOpenURLAction(
                appState: appState,
                windowState: windowState,
                openDocument: opensLinksInSheet ? nil : { url in
                    let preview = design.preview
                    revealInspector(.preview)
                    Task { await preview.open(.document(url)) }
                },
                openBrowserLink: { link in
                    if browserLink == nil { browserLink = link }
                },
                openWebPage: { url in
                    revealBrowser().open(url)
                }
            ))
            .toolbar {
                let thread = appState.resolveCurrentSessionId(windowState.currentSessionId ?? windowState.newSessionKey)
                if let session = appState.agentBrowsers[thread] {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Agent Browser", systemImage: "cursorarrow.rays") {
                            design.requestedAgentTab = session.id
                            _ = revealBrowser()
                        }
                        .help("Watch Agent Browser")
                        .accessibilityIdentifier("watch-agent-browser")
                    }
                }
            }
            .browserLinkSheet($browserLink, appState: appState)
            .sheet(isPresented: $showsSheet) {
                NavigationStack {
                    WorkspaceBrowserView()
                        .navigationTitle("Browser")
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { showsSheet = false }
                            }
                        }
                }
                .frame(minWidth: 560, idealWidth: 900, minHeight: 420, idealHeight: 680)
            }
            .environment(design.browser)
            .environment(design)
            .onChange(of: pendingBrowserURLs, initial: true) { _, urls in
                guard !urls.isEmpty else { return }
                pendingBrowserURLs.removeAll()
                let browser = revealBrowser()
                for url in urls { browser.addTab(url: url) }
            }
            .onAppear {
                design.revealBrowser = revealBrowser
                appState.designSessions[ObjectIdentifier(windowState)] = design
            }
            .onDisappear {
                if appState.designSessions[ObjectIdentifier(windowState)] === design {
                    appState.designSessions.removeValue(forKey: ObjectIdentifier(windowState))
                }
                design.revealBrowser = nil
            }
    }

    private func revealBrowser() -> WorkspaceBrowser {
        if opensLinksInSheet {
            showsSheet = true
            return design.browser
        }
        revealInspector(.browser)
        return design.inspectorBrowser
    }

    private func revealInspector(_ kind: InspectorTabKind) {
        windowState.revealInspector(kind)
        appState.showRightSidebar = true
    }
}
