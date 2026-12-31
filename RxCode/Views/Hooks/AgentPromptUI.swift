import RxCodeChatKit
import RxCodeCore
import SwiftUI

/// Agent confirmations and interactive views share one sheet presentation.
struct AgentPromptUIModifier: ViewModifier {
    var scopedToSession = false
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState

    private enum Prompt: Identifiable {
        case confirmation(AgentConfirmation)
        case dialog(AgentUIDialog)
        case enableExtension(ExtensionEnablementRequest)

        var id: UUID {
            switch self {
            case .confirmation(let item): item.id
            case .dialog(let item): item.id
            case .enableExtension(let request): request.id
            }
        }
    }

    private var hostsChat: Bool {
        scopedToSession || (windowState.generalRoute?.hostsChat ?? true)
    }

    private var presentedPrompt: Prompt? {
        let sessionKey = appState.resolveCurrentSessionId(windowState.currentSessionId ?? windowState.newSessionKey)
        if hostsChat,
           let confirmation = appState.agentConfirmations(forSession: sessionKey).first,
           !confirmation.isMinimized {
            return .confirmation(confirmation)
        }
        if hostsChat,
           let request = appState.extensionEnablementRequests.first(where: {
               appState.resolveCurrentSessionId($0.sessionKey) == sessionKey
                   || $0.relaySessionKey.map(appState.resolveCurrentSessionId) == sessionKey
           }) {
            return .enableExtension(request)
        }
        return appState.agentPrompts.dialogs.first(where: { dialog in
            guard !dialog.isPetPresentation else { return false }
            let dialogSession = appState.resolveCurrentSessionId(dialog.sessionKey)
            // Keep a subagent's interactive UI in its own chat and the chat
            // it was forwarded to, even if neither is currently on screen.
            if let relay = dialog.relaySessionKey {
                return hostsChat && (appState.resolveCurrentSessionId(relay) == sessionKey
                    || (!dialog.inlineAtSource && dialogSession == sessionKey))
            }
            if dialogSession == sessionKey { return true }
            guard !scopedToSession else { return false }
            return !appState.registeredWindows().contains { candidate in
                candidate !== windowState
                    && appState.resolveCurrentSessionId(candidate.currentSessionId ?? candidate.newSessionKey) == dialogSession
            }
        }).map { .dialog($0) }
    }

    func body(content: Content) -> some View {
        let prompt = presentedPrompt
        content
            .jsonUIMiniAppPresentation()
            .background {
                if !scopedToSession {
                    WindowAttentionBadge(attention: appState.windowAttention(in: windowState))
                }
            }
            .sheet(isPresented: Binding(
                get: { prompt != nil },
                set: { isPresented in
                    guard !isPresented, let prompt else { return }
                    switch prompt {
                    case .confirmation(let confirmation):
                        appState.setAgentConfirmationMinimized(id: confirmation.id, minimized: true)
                    case .enableExtension(let request):
                        appState.extensionEnablementRequests.removeAll { $0.id == request.id }
                    case .dialog(let dialog):
                        appState.dismissAgentUIDialog(id: dialog.id)
                    }
                }
            )) {
                if let prompt = presentedPrompt {
                    Group {
                        switch prompt {
                        case .confirmation(let confirmation):
                            AgentConfirmationSheet(confirmation: confirmation)
                                .environment(appState)
                                .environment(windowState)
                        case .enableExtension(let request):
                            NavigationStack {
                                VStack(spacing: 0) {
                                    SubagentPromptSourceLabel(sessionKey: request.sessionKey)
                                        .padding(.horizontal, 20)
                                    SystemExtensionBrowser()
                                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                                }
                                .navigationTitle("Enable \(request.name)")
                                .toolbar {
                                    Button("Cancel") {
                                        appState.extensionEnablementRequests.removeAll { $0.id == request.id }
                                    }
                                    .keyboardShortcut(.cancelAction)
                                }
                            }
                            .environment(appState)
                            .environment(windowState)
                            .frame(minWidth: 540, minHeight: 480)
                        case .dialog(let dialog):
                            AgentUIDialogSheet(dialog: dialog) {
                                appState.dismissAgentUIDialog(id: dialog.id)
                            }
                            .environment(\.jsonUIChatHost, appState.chatActionHost(window: windowState, session: dialog.sessionKey))
                            .environment(appState)
                            .environment(windowState)
                        }
                    }
                    .id(prompt.id)
                }
            }
            .environment(\.jsonUIChatHost, appState.chatActionHost(window: windowState, session: windowState.currentSessionId))
            .environment(\.openJSONUIDialog) { payload in
                guard let spec = payload.spec else { return }
                appState.openAgentUIView(
                    title: payload.title,
                    spec: spec,
                    sessionKey: windowState.currentSessionId ?? windowState.newSessionKey
                )
            }
    }
}

private struct AgentConfirmationSheet: View {
    @Environment(AppState.self) private var appState
    let confirmation: AgentConfirmation

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Confirmation")
                    .font(.headline)
                Spacer()
                Button("Hide") {
                    appState.setAgentConfirmationMinimized(id: confirmation.id, minimized: true)
                }
                .keyboardShortcut(.cancelAction)
                .help("Hide without deciding. Reopen from the banner above the input box.")
                .accessibilityIdentifier("agent-confirmation-hide")
            }
            .padding(20)

            ClaudeThemeDivider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    SubagentPromptSourceLabel(sessionKey: confirmation.sessionKey)
                    Text(confirmation.request.title)
                        .font(.title2.bold())
                    if let message = confirmation.request.message {
                        MarkdownContentView(text: message)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            ClaudeThemeDivider()

            HStack {
                Spacer()
                Button(confirmation.request.cancelLabel) {
                    appState.resolveAgentConfirmation(id: confirmation.id, confirmed: false)
                }
                Button(confirmation.request.confirmLabel, role: confirmation.request.isDestructive ? .destructive : nil) {
                    appState.resolveAgentConfirmation(id: confirmation.id, confirmed: true)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(20)
        }
        .frame(minWidth: 480, idealWidth: 560, maxWidth: .infinity,
               minHeight: 320, idealHeight: 420, maxHeight: .infinity)
    }
}

/// Keeps a minimized confirmation accessible above its originating chat composer.
struct AgentConfirmationBanner: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState

    var body: some View {
        if let confirmation = appState.agentConfirmations(forSession: windowState.currentSessionId ?? windowState.newSessionKey).first, confirmation.isMinimized {
            PendingActionBanner(
                icon: "questionmark.circle.fill",
                title: confirmation.request.title,
                actionTitle: String(localized: "Expand")
            ) {
                appState.setAgentConfirmationMinimized(id: confirmation.id, minimized: false)
            }
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .accessibilityIdentifier("agent-confirmation-banner")
            .help("Expand the pending confirmation")
        }
    }
}

/// An agent's json-render view shown in its own sheet. Closing it keeps the
/// view in the thread's Views list in the inspector.
private struct AgentUIDialogSheet: View {
    let dialog: AgentUIDialog
    let onDone: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    SubagentPromptSourceLabel(sessionKey: dialog.sessionKey)
                    JSONUIRenderer(spec: dialog.spec)
                }
                .padding(20)
            }
            .navigationTitle(dialog.title ?? String(localized: "Interactive View"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onDone)
                        .keyboardShortcut(.defaultAction)
                        .help("Close. The view stays in this thread's Views list in the inspector.")
                }
            }
        }
        .frame(minWidth: 560, idealWidth: 720, maxWidth: .infinity,
               minHeight: 480, idealHeight: 640, maxHeight: .infinity)
        // Esc closes the dialog the same way as Done. A no-op after Done.
        .onDisappear(perform: onDone)
    }
}

extension View {
    /// Attach the agent confirmation and UI dialog sheets.
    func agentPromptUI(scopedToSession: Bool = false) -> some View {
        modifier(AgentPromptUIModifier(scopedToSession: scopedToSession))
    }
}
