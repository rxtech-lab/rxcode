import SwiftUI
import RxCodeCore

public extension EnvironmentValues {
    @Entry var closeAgentApp: (() -> Void)? = nil
    @Entry var agentAppDestination: ((UUID, [String: JSONValue]) -> AnyView)? = nil
}

public struct AgentAppsView: View {
    @Environment(\.closeAgentApp) private var closeCard
    @Environment(\.dismiss) private var dismiss
    let review: ((AgentAppCommand) async throws -> AgentAppCode)?
    let apps: [AgentApp]
    let online: Bool
    let selected: UUID?
    let code: (UUID) -> AgentAppCode?
    let perform: (AgentAppCommand) async throws -> Void
    let runtime: RemoteAgentContact?
    let add: ((RuntimeAgentApp) async throws -> Void)?
    @State private var published: [RuntimeAgentApp] = []
    @State private var preview: RuntimeAgentApp?
    @State private var loading = false
    @State private var loadError: String?
    @State private var opened: AgentApp?

    public init(apps: [AgentApp], online: Bool = true, selected: UUID? = nil,
                runtime: RemoteAgentContact? = nil, add: ((RuntimeAgentApp) async throws -> Void)? = nil,
                review: ((AgentAppCommand) async throws -> AgentAppCode)? = nil,
                code: @escaping (UUID) -> AgentAppCode? = { _ in nil },
                perform: @escaping (AgentAppCommand) async throws -> Void) {
        self.runtime = runtime
        self.add = add
        self.review = review
        self.apps = apps
        self.online = online
        self.selected = selected
        self.code = code
        self.perform = perform
    }

    public var body: some View {
        Group {
            if let selected {
                detail(selected) { if let closeCard { closeCard() } else { dismiss() } }
            } else if apps.isEmpty && published.isEmpty {
                if let runtime {
                    ContentUnavailableView {
                        Label("No Apps", systemImage: "square.grid.2x2")
                    } description: {
                        Text(loadError ?? String(localized: "Ask \(runtime.name) to create an app.", bundle: .module))
                    } actions: {
                        Button("Refresh", systemImage: "arrow.clockwise") { Task { await load() } }
                    }
                } else {
                    ContentUnavailableView("No Apps", systemImage: "square.grid.2x2",
                        description: Text(online ? "Ask this agent to build a live app, such as a Mac battery monitor." : "Connect to your Mac to load apps."))
                }
            } else {
                List {
                    if let loadError { Text(loadError).foregroundStyle(.secondary) }
                    if let runtime {
                        let available = published.filter { item in !apps.contains { $0.id == item.id } }
                        if !available.isEmpty {
                            Section(runtime.machineName) {
                                ForEach(available) { item in
                                    Button { preview = item } label: {
                                        Label(item.title, systemImage: "square.grid.2x2")
                                    }
                                }
                            }
                        }
                    }
                    ForEach(apps) { app in
                        Button { opened = app } label: {
                            HStack {
                                Image(systemName: "square.grid.2x2.fill").foregroundStyle(Color.accentColor)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(app.title).font(.headline)
                                    Text("\(app.host) · \(app.interval.map { "\($0)s" } ?? "Manual")")
                                    if let date = app.updated { Text(date, style: .relative) }
                                }
                                Spacer()
                                Text(online ? app.status.rawValue.capitalized : "Offline").foregroundStyle(.secondary)
                                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
                .sheet(item: $preview) { item in RuntimeAppPreview(app: item, add: online ? add : nil) }
                .sensoryFeedback(.selection, trigger: preview?.id)
                .sheet(item: $opened) { item in detail(item.id) { opened = nil } }
                .sensoryFeedback(.selection, trigger: opened?.id)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Apps")
        .task(id: runtime?.id) { await load() }
        .toolbar {
            if runtime != nil && (!apps.isEmpty || !published.isEmpty) {
                ToolbarItem { Button("Refresh", systemImage: "arrow.clockwise") { Task { await load() } } }
            }
        }
        .overlay { if loading { ProgressView().padding().glassEffect() } }
    }

    private func load() async {
        guard let runtime, selected == nil, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let entries = try await runtime.publishedApps()
            try Task.checkCancellation()
            published = entries
            loadError = nil
        } catch {
            if !Task.isCancelled {
                published = []
                loadError = error.localizedDescription
            }
        }
    }

    private func detail(_ id: UUID, close: @escaping () -> Void) -> some View {
        NavigationStack {
            Group {
                if let app = apps.first(where: { $0.id == id }) {
                    AgentAppDetail(app: app, online: online, code: code(id), review: review, close: close, perform: perform)
                } else {
                    ContentUnavailableView("App Unavailable", systemImage: "square.dashed",
                                           description: Text("This app was deleted or has not synced yet."))
                }
            }.toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done", action: close).accessibilityIdentifier("agent-app-done") } }
        }
        .interactiveDismissDisabled()
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 560, minHeight: 480, idealHeight: 620, maxHeight: .infinity)
        #endif
    }
}

// SwiftUI can cancel the pull gesture's task when the synced view changes.
// Keep waiting for the Mac's acknowledgement without resending the command.
@MainActor
func performAgentAppRefresh(_ operation: @escaping @MainActor () async throws -> Void) async throws {
    try await Task { try await operation() }.value
}

private struct AgentAppDetail: View {
    let app: AgentApp
    let online: Bool
    let code: AgentAppCode?
    let review: ((AgentAppCommand) async throws -> AgentAppCode)?
    let close: () -> Void
    @State private var reviewed: AgentAppCode?
    let perform: (AgentAppCommand) async throws -> Void
    @State private var draft: [String: JSONValue]?
    @State private var deleting = false
    @State private var editing = false
    @State private var reviewing = false
    @State private var seconds = 60
    @State private var automatic = false
    @State private var busy = 0
    @State private var error: String?
    @State private var feedback = 0

    private var running: Bool { online && app.status == .running }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label(app.host, systemImage: "desktopcomputer")
                Text(online ? app.status.rawValue.capitalized : "Offline · Last synced view").foregroundStyle(.secondary)
                if let updated = app.updated { Text("Updated \(updated.formatted())").font(.caption) }
                if app.status == .pending {
                    if let code = code ?? reviewed {
                        Text("\(code.language.rawValue.capitalized) · \(code.power == true ? "Read Mac power" : "No power access")")
                        Text(app.interval.map { "Refresh every \($0) seconds" } ?? "Manual refresh")
                        Text(verbatim: code.source).font(.body.monospaced()).textSelection(.enabled)
                        Button("Approve and Run") { reviewing = true }.disabled(!online || busy > 0)
                    } else if let review, online {
                        Button("Review Code") {
                            busy += 1
                            Task {
                                defer { busy -= 1 }
                                do { reviewed = try await review(.init(app, .review)) }
                                catch { self.error = error.localizedDescription }
                            }
                        }.disabled(busy > 0)
                    } else {
                        Text("Connect to the Mac to review this app.")
                    }
                } else {
                    AgentAppContent(app: app, draft: $draft) { name, inputs in send(.invoke(name, inputs)) }
                        .disabled(!running || busy > 0)
                        .allowsHitTesting(running && busy == 0)
                    if let failure = app.failure { Text(verbatim: failure).foregroundStyle(.red) }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding()
        }
        #if os(iOS)
        .scrollBounceBehavior(.always, axes: .vertical)
        .refreshable { await refresh() }
        .accessibilityAction(named: "Refresh") { Task { await refresh() } }
        #endif
        .navigationTitle(app.title)
        .overlay { if busy > 0 { ProgressView().padding().background(.regularMaterial, in: Capsule()).allowsHitTesting(false) } }
        .toolbar {
            #if os(macOS)
            if running {
                ToolbarItem(placement: .primaryAction) {
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } }
                        .keyboardShortcut("r", modifiers: .command)
                        .disabled(busy > 0)
                        .accessibilityIdentifier("agent-app-refresh")
                }
            }
            #endif
            ToolbarItem(placement: .automatic) {
                Menu("Manage", systemImage: "ellipsis.circle") {
                    if running {
                        Button("Auto-refresh…") { seconds = app.interval ?? 60; automatic = app.interval != nil; editing = true }
                        Button("Stop Logic") { send(.stop) }
                    } else if app.status == .stopped {
                        Button("Resume") { send(.resume) }
                    }
                    Button("Delete App…", role: .destructive) { deleting = true }
                }.disabled(!online)
            }
        }
        .confirmationDialog("Delete \(app.title) from \(app.host)?", isPresented: $deleting, titleVisibility: .visible) {
            Button("Delete App", role: .destructive) { send(.delete) }
        }
        .alert("Run generated code on \(app.host)?", isPresented: $reviewing) {
            Button("Run") { send(.approve) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Only approve code you trust. It can run while the app window is closed.") }
        .alert("App action failed", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
        .sensoryFeedback(.success, trigger: feedback)
        .sensoryFeedback(.error, trigger: error)
        .sheet(isPresented: $editing) {
            NavigationStack {
                Form {
                    Toggle("Auto-refresh", isOn: $automatic)
                    if automatic { TextField("Seconds (15–86400)", value: $seconds, format: .number) }
                }.formStyle(.grouped).frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle("Refresh Settings")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { editing = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") { editing = false; send(.interval(automatic ? seconds : nil)) }
                            .disabled(automatic && !(15...86400).contains(seconds))
                    }
                }
            }
            #if os(macOS)
            .frame(minWidth: 380, minHeight: 240, maxHeight: .infinity)
            #endif
        }
    }

    private func refresh() async {
        guard running, busy == 0 else { return }
        await run(.invoke("refresh", draft ?? app.inputs))
    }

    private func send(_ action: AgentAppAction) {
        Task { await run(action) }
    }

    private func run(_ action: AgentAppAction) async {
        guard online else { return }
        busy += 1
        defer { busy -= 1 }
        do {
            var command = AgentAppCommand(app, action)
            if case .stop = action { command.frozenInputs = draft }
            if case .approve = action { command.reviewedCode = reviewed }
            if case .invoke("refresh", _) = action {
                try await performAgentAppRefresh { [command] in try await perform(command) }
            } else {
                try await perform(command)
            }
            feedback += 1
            if case .delete = action { close() }
        } catch is CancellationError {
            return
        } catch { self.error = error.localizedDescription }
    }
}

private struct AgentAppContent: View {
    let app: AgentApp
    @Binding var draft: [String: JSONValue]?
    let invoke: (String, [String: JSONValue]) -> Void
    @State private var interaction: JSONUIInteraction

    init(app: AgentApp, draft: Binding<[String: JSONValue]?>, invoke: @escaping (String, [String: JSONValue]) -> Void) {
        self.app = app
        self.invoke = invoke
        self._draft = draft
        let initial = JSONUIInteraction(spec: app.rendered)
        initial.values = app.inputs
        initial.onInvoke = invoke
        _interaction = State(initialValue: initial)
    }

    var body: some View {
        JSONUIRenderer(spec: app.rendered, interaction: interaction)
            .onChange(of: interaction.values) { draft = interaction.values }
            .onChange(of: app.revision) {
                let next = JSONUIInteraction(spec: app.rendered)
                next.values = app.status == .running ? interaction.values : app.inputs
                next.onInvoke = invoke
                interaction = next
            }
    }
}
