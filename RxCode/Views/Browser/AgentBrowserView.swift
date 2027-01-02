import RxCodeCore
import RxCodeSync
import SwiftUI

struct AgentBrowserTab: View {
    @ObservedObject var tab: WorkspaceBrowserTab
    let selected: Bool
    let select: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "cursorarrow.rays")
                .foregroundStyle(ClaudeTheme.accent)
            Text("Agent Browser").lineLimit(1)
                .font(.system(size: ClaudeTheme.size(12), weight: .medium))
            WorkspaceTabCloseButton(isVisible: true, help: "End browser session", action: close)
        }
        .padding(.horizontal, 9)
        .frame(height: 28)
        .workspaceTabChip(selected: selected, hovered: false)
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .help(tab.title)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
        .accessibilityAction(named: "End browser session", close)
        .accessibilityIdentifier("agent-browser-tab")
    }
}

struct AgentBrowserView: View {
    let session: AgentBrowserSession
    @ObservedObject var tab: WorkspaceBrowserTab
    @State private var frame: BrowserFrame?

    // A windowless WebKit page suspends animation frames and media loading.
    // Shared tabs already have a host in their owner's window.
    private var showsLiveWebView: Bool { tab.engine == .webkit && !session.shared }

    init(session: AgentBrowserSession) {
        self.session = session
        self.tab = session.tab
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if tab.isLoading { ProgressView().controlSize(.small) }
                else { Image(systemName: "globe").foregroundStyle(.secondary) }
                Text(tab.title).font(.headline).lineLimit(1)
                Spacer(minLength: 4)
                if session.shared {
                    Button("Take Over") { session.end() }
                } else {
                    Text(tab.engine.shortTitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            ClaudeThemeDivider()
            ZStack {
                if let failure = tab.failure {
                    ContentUnavailableView("Couldn’t load page", systemImage: "globe", description: Text(failure))
                } else if showsLiveWebView {
                    Color.clear.overlay {
                        BrowserWebView(webView: tab.webView)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                        if let marked = session.feed.markedFrame, let marker = marked.marker {
                            AgentBrowserMarkerView(marker).id(marked.frameNumber)
                        }
                    }
                    .clipped()
                } else if let frame {
                    AgentBrowserImage(frame: frame, showMarker: session.feed.markedFrame?.frameNumber == frame.frameNumber)
                } else {
                    ProgressView("Connecting to Agent Browser…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ClaudeTheme.surfaceSecondary)
        }
        .task(id: session.id) {
            frame = nil
            guard !showsLiveWebView else { return }
            for await next in session.feed.subscribe(to: session) {
                guard !Task.isCancelled else { return }
                frame = next
            }
        }
        .accessibilityIdentifier("agent-browser-page")
    }
}

struct AgentBrowserImage: View {
    let frame: BrowserFrame
    var showMarker = true

    var body: some View {
        if let image = NSImage(data: frame.image) {
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
                .overlay {
                    if showMarker, let marker = frame.marker {
                        AgentBrowserMarkerView(marker).id(frame.frameNumber)
                    }
                }
                .accessibilityLabel(frame.title)
        }
    }
}

struct BrowserSharingButton: View {
    @Environment(AppState.self) private var app
    @Environment(WorkspaceDesignSession.self) private var design
    @ObservedObject var tab: WorkspaceBrowserTab
    @State private var request: ShareRequest?

    private struct ShareRequest: Identifiable {
        let id = UUID()
        let thread: String
        let tabID: UUID
        let address: URL
        let title: String
    }

    var body: some View {
        if let session = tab.agentSession {
            Button("Take Over") { session.end() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .accessibilityIdentifier("browser-take-over")
        } else if let window = design.window {
            let thread = app.resolveCurrentSessionId(window.currentSessionId ?? window.newSessionKey)
            Button {
                guard let address = tab.address else { return }
                request = ShareRequest(thread: thread, tabID: tab.id, address: address, title: tab.title)
            } label: {
                Label("Share with Agent", systemImage: "cursorarrow.rays").labelStyle(.iconOnly)
            }
            .help("Share tab with the agent in this thread")
            .disabled(tab.address == nil)
            .accessibilityIdentifier("browser-share-agent")
            .confirmationDialog("Share Tab with Agent?", isPresented: Binding(
                get: { request != nil }, set: { if !$0 { request = nil } }
            ), presenting: request) { item in
                Button("Share Tab") {
                    guard tab.id == item.tabID, tab.address == item.address,
                          app.resolveCurrentSessionId(window.currentSessionId ?? window.newSessionKey) == item.thread else { return }
                    app.agentBrowsers.share(tab, with: item.thread)
                }
            } message: { item in
                Text("The agent in this thread can read, control and capture “\(item.title)” until you take over. This replaces its current browser session.")
            }
        }
    }
}
