import RxCodeChatKit
import RxCodeCore
import SwiftUI

/// Each signed-in SSH session lives as long as its own non-restorable chat window.
@MainActor
final class RuntimeAgentWindow: NSObject, NSWindowDelegate {
    private static var active: [UUID: RuntimeAgentWindow] = [:]
    private let request: RuntimeRepairRequest
    private let appState: AppState
    private let window: WindowState
    private let disconnect: () -> Void
    private let panel = NSWindow(
        contentRect: .zero,
        styleMask: [.titled, .closable, .miniaturizable, .resizable],
        backing: .buffered, defer: false)

    @discardableResult
    static func open(
        appState: AppState, request: RuntimeRepairRequest, tools: [ServerTool],
        window: WindowState, bridge: ChatBridge, disconnect: @escaping () -> Void
    ) -> NSWindow {
        let owner = RuntimeAgentWindow(
            appState: appState, request: request, window: window, disconnect: disconnect)
        active[request.id] = owner
        let panel = owner.panel
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.tabbingMode = .disallowed
        panel.title = request.tools == nil
            ? String(localized: "Fix \(request.machine)")
            : String(localized: "Developer Tools — \(request.machine)")
        panel.contentViewController = NSHostingController(rootView: RuntimeAgentChat(
            request: request, tools: tools, window: window, bridge: bridge,
            close: { [weak panel] in panel?.performClose(nil) }
        ).environment(appState).appThemeForeground())
        panel.contentMinSize = NSSize(width: 560, height: 480)
        panel.setContentSize(NSSize(width: 800, height: 660))
        panel.delegate = owner
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        return panel
    }

    private init(appState: AppState, request: RuntimeRepairRequest, window: WindowState, disconnect: @escaping () -> Void) {
        self.appState = appState
        self.request = request
        self.window = window
        self.disconnect = disconnect
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard appState.isStreaming(in: window) else { return true }
        guard sender.attachedSheet == nil else { return false }
        let alert = NSAlert()
        alert.messageText = request.tools == nil ? String(localized: "Stop the repair?") : String(localized: "Stop installing?")
        alert.informativeText = request.tools == nil
            ? String(localized: "Closing ends the agent's access to \(request.machine).")
            : String(localized: "Tools that are already installed stay on \(request.machine).")
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Stop and Close")).hasDestructiveAction = true
        alert.beginSheetModal(for: sender) { response in
            if response == .alertSecondButtonReturn { sender.close() }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        Self.active[request.id] = nil
        disconnect()
        if appState.isStreaming(in: window) {
            Task { [appState, window] in await appState.cancelStreaming(in: window) }
        }
    }
}

private struct RuntimeAgentChat: View {
    let request: RuntimeRepairRequest
    let tools: [ServerTool]
    let window: WindowState
    let bridge: ChatBridge
    let close: () -> Void

    @Environment(AppState.self) private var appState
    @State private var showsProgress = false
    @State private var phase = ServerToolsProgressView.Phase.working
    @State private var checking = false
    @State private var connected = false
    @State private var alert: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Label(request.address, systemImage: "server.rack")
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    Spacer()
                    if request.tools != nil {
                        if !showsProgress { installStatus }
                        Button(showsProgress ? "Show Conversation" : "Show Progress") { showsProgress.toggle() }
                            .accessibilityIdentifier("server-tools-toggle-chat")
                    } else if request.check != nil {
                        Button("Test Connection") { check() }.disabled(bridge.isStreaming || checking)
                            .accessibilityIdentifier("runtime-repair-test-connection")
                    }
                }
                .padding(.horizontal, 18).padding(.vertical, 10)
                Divider()
                if showsProgress {
                    progress
                } else {
                    ThreadChatView(serverAddress: request.address) {
                        RepairToolSummary(
                            bridge: bridge, identifier: request.tools == nil
                                ? "runtime-repair-latest-tool-call" : "server-tools-latest-tool-call")
                    }
                    .environment(\.showsTranscriptMessageSlider, false)
                    .modifier(WindowRepositoryStatus())
                    .repairPrompts(window: window, bridge: bridge)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if checking {
                ProgressView("Testing the connection…")
                    .padding(20).glassEffect(.regular, in: .rect(cornerRadius: 20))
            } else if connected {
                Label("Connection works", systemImage: "checkmark.circle.fill")
                    .padding(.horizontal, 18).padding(.vertical, 12)
                    .glassEffect(.regular, in: .capsule).allowsHitTesting(false)
            }
        }
        .task(id: connected) {
            guard connected else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { connected = false }
        }
        // Recheck after follow-up turns, even when the checklist isn't visible.
        .task(id: appState.isStreaming(in: window)) {
            guard request.tools != nil else { return }
            if appState.isStreaming(in: window) { phase = .working } else { await verify() }
        }
        .sensoryFeedback(.success, trigger: phase) { $1 == .ready }
        .sensoryFeedback(.warning, trigger: phase) { if case .missing = $1 { true } else { false } }
        .sensoryFeedback(.success, trigger: connected) { $1 }
        .sensoryFeedback(.error, trigger: alert) { $1 != nil }
        .alert("Repair", isPresented: Binding(get: { alert != nil }, set: { if !$0 { alert = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(alert ?? "")
        }
    }

    @ViewBuilder private var installStatus: some View {
        switch phase {
        case .working:
            EmptyView()
        case .checking:
            ProgressView().controlSize(.small).accessibilityLabel("Running each tool on the server…")
        case .ready:
            Label("Your tools are ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .missing(let missing):
            Label("Not ready yet: \(missing.map(\.title).formatted())", systemImage: "exclamationmark.triangle")
                .lineLimit(1).foregroundStyle(.orange)
        case .unknown:
            Label("The tools couldn't be checked", systemImage: "exclamationmark.triangle")
                .lineLimit(1).foregroundStyle(.orange)
        }
    }

    private var progress: some View {
        let todos = window.currentSessionId.flatMap { appState.latestTodoSnapshot(forSessionId: $0)?.items } ?? []
        return ServerToolsProgressView(
            machine: request.machine, phase: phase, todos: todos,
            progress: ToolInstallProgress(todos: todos, messages: bridge.messages),
            done: close, showChat: { showsProgress = false }, retry: { Task { await verify() } }
        )
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 6) {
                AgentConfirmationBanner()
                PermissionQueueBanner()
            }
            .padding(.bottom, 12)
        }
        .repairPrompts(window: window, bridge: bridge)
    }

    private func verify() async {
        guard let setup = request.tools else { return }
        phase = .checking
        do {
            let missing = try await setup.check().filter(tools.contains)
            guard !Task.isCancelled, !appState.isStreaming(in: window) else { return }
            phase = missing.isEmpty ? .ready : .missing(missing)
        } catch {
            guard !Task.isCancelled, !appState.isStreaming(in: window) else { return }
            phase = .unknown
        }
    }

    private func check() {
        guard let test = request.check else { return }
        checking = true
        connected = false
        Task {
            defer { checking = false }
            do {
                try await test()
                connected = true
            } catch { alert = error.localizedDescription }
        }
    }
}
