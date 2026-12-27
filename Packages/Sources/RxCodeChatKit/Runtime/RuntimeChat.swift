import RuntimeProtocol
import RxCodeCore
import SwiftUI

struct RuntimeLink: View {
    @Environment(\.dismiss) private var dismiss
    let machine: ExecutionMachine
    let project: Project?
    /// Replaced in tests.
    var request: @MainActor (RuntimeCommand, ExecutionMachine) async throws -> RuntimeReply = {
        try await RuntimeDirectory.shared.request($0, on: $1)
    }
    @State private var clone = true
    @State private var repository = ""
    @State private var name = ""
    @State private var branch = ""
    @State private var busy = false
    @State private var error: String?
    @State private var workspaceID = UUID()
    @State private var access: RuntimeGitAccess?

    var body: some View {
        NavigationStack {
            Form {
                Section(machine.name) {
                    Picker("Working copy", selection: $clone) {
                        Text("Clone Repository").tag(true)
                        Text("Link Existing Folder").tag(false)
                    }
                    if clone {
                        TextField("HTTPS or SSH repository URL", text: $repository)
                        TextField("Branch (default if empty)", text: $branch)
                    }
                    TextField("Folder name", text: $name)
                }
                Section {
                    Text("~/.local/share/rxcode/workspaces/\(name)").font(.body.monospaced())
                    Text(
                        "Only committed changes travel through Git. Files on your other devices will stay where they are."
                    )
                    if clone {
                        Text("If the repository is private and \(machine.name) can’t open it, you can sign in to Git in the next step.")
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(project?.name ?? "Remote Project")
            .onAppear {
                // Also runs on the way back from the sign-in page.
                guard name.isEmpty, repository.isEmpty else { return }
                name = project?.name ?? ""
                if let repo = project?.gitHubRepo {
                    repository = repo.contains("://") ? repo : "https://github.com/" + repo
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(clone ? "Clone" : "Link") { submit() }
                        .disabled(busy || name.isEmpty || (clone && repository.isEmpty))
                }
            }
            .navigationDestination(item: $access) { access in
                GitSignIn(access: access, machineName: machine.name, busy: busy) { submit($0) }
            }
        }
        .overlay {
            if busy {
                ProgressView("Preparing \(machine.name)…").padding().background(.regularMaterial)
            }
        }
        .sensoryFeedback(.error, trigger: error) { $1 != nil }
        .alert(
            "Project unavailable",
            isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
        .runtimeSize()
    }

    private func submit(_ credential: RuntimeGitCredential? = nil) {
        busy = true
        let id = project?.id ?? workspaceID
        let command: RuntimeCommand =
            clone
            ? .clone(
                id: id, repository: Self.address(repository), folder: name, branch: branch.isEmpty ? nil : branch,
                credential: credential)
            : .link(id: id, folder: name)
        Task {
            defer { busy = false }
            do {
                _ = try await request(command, machine)
                dismiss()
            } catch let failure as GitAccessRequired {
                if access != nil {
                    // Still refused after signing in.
                    error =
                        failure.access.usesSSH
                        ? String(localized: "\(failure.access.host) doesn’t accept the key yet. Check that you added it to an account that can open this repository.", bundle: .module)
                        : String(localized: "\(failure.access.host) refused this sign-in. Check the username, and that the token can read this repository.", bundle: .module)
                }
                access = failure.access
            } catch let failure as RuntimeFailure where clone && failure.message == Self.legacyFailure {
                error = String(localized: "\(machine.name) couldn’t clone this repository. If it is private, update the runtime to sign in to Git from here, or set up Git on the server.", bundle: .module)
            } catch { self.error = error.localizedDescription }
        }
    }

    /// What runtimes that can't ask for a Git sign-in report for every failed clone.
    static let legacyFailure = "Git operation failed. Check repository access on the runtime."

    /// Turns the short SSH form that hosts offer to copy, git@host:owner/repo, into a URL.
    static func address(_ text: String) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = text.wholeMatch(of: /([\w.-]+@[\w.-]+):\/?([^\/].*)/) else { return text }
        return "ssh://\(match.1)/\(match.2)"
    }
}

struct RuntimeChat: View {
    let machine: ExecutionMachine
    let agent: RuntimeAgent?
    let workspace: RuntimeWorkspace?
    let initial: RuntimeRun?
    var task: ProjectTask?
    var availableAgents: [RuntimeAgent] = []
    var showsMachineHeader = true
    @State private var selectedAgent: UUID?
    private var actingAgent: RuntimeAgent? {
        agent ?? availableAgents.first { $0.id == selectedAgent }
    }
    @State private var timeline: [RuntimeRun] = []
    @State private var draft = ""
    @State private var model = ""
    @State private var provider = RuntimeProvider.codex
    @State private var submitting: RuntimeSubmission?
    @State private var busy = false
    @State private var errorMessage: String?
    @State private var changes: String?
    @State private var offline = false
    @State private var page: AgentPage?
    @State private var calling = false
    @State private var initialized = false
    private let directory = RuntimeDirectory.shared
    private var current: RuntimeRun? { timeline.last }
    private var status: RuntimeStatus? { directory.statuses[machine.id] }

    var body: some View {
        conversation
            .navigationTitle(actingAgent?.name ?? workspace?.path ?? machine.name)
            .sensoryFeedback(.success, trigger: current?.id)
            .toolbar {
                if let agent {
                    ToolbarItem {
                        Button("Voice Chat", systemImage: "phone") { calling = true }
                            .disabled(busy || offline || current?.phase.active == true || submitting != nil
                                || status?.allows(.conversations) != true
                                || status?.installed.contains(agent.provider) != true)
                    }
                    ToolbarItem {
                        Menu {
                            Button("New Conversation", systemImage: "square.and.pencil") {
                                timeline = []
                                provider = agent.provider
                                model = agent.model ?? ""
                            }.disabled(busy || submitting != nil || current?.phase.active == true)
                            ForEach(AgentPage.allCases) { item in
                                if status?.allows(item == .history ? .conversations : .agentAutomation) == true {
                                    Button(item.title, systemImage: item.symbol) { page = item }
                                }
                            }
                        } label: { Label("Agent Actions", systemImage: "ellipsis.circle") }
                    }
                }
            }
            .sheet(isPresented: $calling) {
                if let agent {
                    RuntimeVoiceCall(machine: machine, agent: agent, workspace: workspace, timeline: $timeline)
                }
            }
            .sheet(item: $page) { item in
                if let agent { RuntimeAgentPage(machine: machine, agent: agent, page: item) }
            }
            .task {
                provider =
                    initial?.submission.provider ?? agent?.provider ?? status?.installed.first ?? .codex
                model = initial?.submission.model ?? agent?.model ?? ""
                if let initial, !initialized { timeline = [initial] }
                initialized = true
                if let task, timeline.isEmpty, draft.isEmpty {
                    draft = [task.title, task.details].filter { !$0.isEmpty }.joined(separator: "\n\n")
                }
                while !Task.isCancelled {
                    if let turn = current {
                        do {
                            let result = try await directory.request(
                                .fetch(turn.id, after: turn.events.count), on: machine)
                            if var fresh = result.runs?.first, current?.id == turn.id {
                                fresh.events = turn.events + fresh.events
                                timeline[timeline.count - 1] = fresh
                                offline = false
                                if timeline.count == 1, var ancestor = fresh.submission.parent {
                                    var history: [RuntimeRun] = []
                                    while history.count < 50,
                                        let parent = try await directory.request(
                                            .fetch(ancestor, after: 0), on: machine
                                        ).runs?.first
                                    {
                                        history.insert(parent, at: 0)
                                        guard let previous = parent.submission.parent else { break }
                                        ancestor = previous
                                    }
                                    if timeline.first?.id == turn.id { timeline.insert(contentsOf: history, at: 0) }
                                }
                            }
                        } catch { offline = true }
                    }
                    try? await Task.sleep(for: .seconds(current?.phase.active == true ? 1 : 3))
                }
            }
            .alert(
                "Request failed on \(machine.name)",
                isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
            .sheet(isPresented: Binding(get: { changes != nil }, set: { if !$0 { changes = nil } })) {
                NavigationStack {
                    ScrollView {
                        Text(
                            changes?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                                ? changes ?? "" : "No changes"
                        )
                        .font(.body.monospaced()).textSelection(.enabled).padding()
                    }
                    .navigationTitle("Changes · \(machine.name)")
                    .toolbar { Button("Done") { changes = nil } }
                }.runtimeSize()
            }
    }

    private var conversation: some View {
        VStack(spacing: 0) {
            if showsMachineHeader || offline {
                HStack {
                    if let agent { RuntimeAvatar(agent: agent, machine: machine, size: 30) }
                    Label(machine.name, systemImage: "server.rack").font(.headline)
                    Spacer()
                    if offline { Text("Offline · Reconnecting").foregroundStyle(.orange) }
                    if let workspace {
                        NavigationLink {
                            RuntimeFiles(machine: machine, workspace: workspace)
                        } label: {
                            Label("Files", systemImage: "folder").labelStyle(.iconOnly)
                        }
                        Button("Changes", systemImage: "arrow.triangle.branch") {
                            run {
                                let response = try await directory.request(.changes(workspace.id), on: machine)
                                changes = String(decoding: response.data ?? Data(), as: UTF8.self)
                            }
                        }
                    }
                }.padding()
                Divider()
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(timeline) { turn in
                        Text(turn.submission.prompt)
                            .padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 14))
                            .frame(maxWidth: .infinity, alignment: .trailing)
                        ForEach(grouped(turn.events)) { event in
                            if event.kind == .text {
                                MarkdownContentView(text: event.text)
                            } else {
                                Text(event.text).font(.callout.monospaced()).foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }.padding()
            }
            .defaultScrollAnchor(.bottom)
            .overlay {
                if timeline.isEmpty {
                    ContentUnavailableView(
                        "New Conversation", systemImage: "bubble.left.and.bubble.right",
                        description: Text(actingAgent?.name ?? workspace?.path ?? machine.name)
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            if let turn = current, let approval = turn.pending {
                HStack {
                    Text(approval.detail).textSelection(.enabled)
                    Spacer()
                    if status?.allows(.approvals) == true {
                        Button("Deny", role: .destructive) { decide(turn, approval, false) }
                        Button("Allow Once") { decide(turn, approval, true) }.buttonStyle(.borderedProminent)
                    }
                }.padding().disabled(busy || offline)
            }
            Divider()
            VStack {
                if current == nil, agent == nil, !availableAgents.isEmpty {
                    Picker("Run as", selection: $selectedAgent) {
                        Text("Coding agent").tag(nil as UUID?)
                        ForEach(availableAgents) { profile in
                            Text(profile.name).tag(Optional(profile.id))
                        }
                    }
                    .disabled(submitting != nil)
                    .onChange(of: selectedAgent) {
                        provider = actingAgent?.provider ?? status?.installed.first ?? .codex
                        model = actingAgent?.model ?? ""
                    }
                }
                if let actingAgent {
                    HStack {
                        Label(actingAgent.name, systemImage: "person.crop.circle")
                        Spacer()
                        Text(actingAgent.provider.name + (actingAgent.model.map { " · " + $0 } ?? ""))
                    }.font(.callout).foregroundStyle(.secondary)
                    if status?.installed.contains(actingAgent.provider) == false {
                        Text("Install \(actingAgent.provider.name) on \(machine.name) before sending.")
                            .font(.callout).foregroundStyle(.orange)
                    }
                } else if current == nil {
                    RuntimeModelFields(status: status, provider: $provider, model: $model)
                        .task { await RemoteAgents.loadModels(on: machine) }
                }
                HStack {
                    TextField("Message \(actingAgent?.name ?? machine.name)", text: $draft, axis: .vertical)
                        .lineLimit(1...6)
                        .disabled(submitting != nil)
                    if let turn = current, turn.phase.active {
                        Button("Interrupt") {
                            run { _ = try await directory.request(.interrupt(turn.id), on: machine) }
                        }
                    } else {
                        Button(submitting == nil ? "Send" : "Retry") { send() }
                            .buttonStyle(.borderedProminent)
                            .disabled(
                                draft.isEmpty || status?.allows(.conversations) != true
                                    || status?.installed.contains(provider) != true
                                    || !initialized)
                    }
                }
            }.padding().disabled(busy || offline)
        }
    }

    private func grouped(_ events: [RuntimeRun.Event]) -> [RuntimeRun.Event] {
        var result: [RuntimeRun.Event] = []
        for event in events {
            if event.kind == .text, let last = result.last, last.kind == .text {
                result[result.count - 1] = .init(id: last.id, kind: .text, text: last.text + event.text)
            } else {
                result.append(event)
            }
        }
        return result
    }

    private func run(_ block: @escaping @MainActor () async throws -> Void) {
        busy = true
        Task {
            defer { busy = false }
            do { try await block() } catch { errorMessage = error.localizedDescription }
        }
    }
    private func decide(_ turn: RuntimeRun, _ request: RuntimeApproval, _ allow: Bool) {
        run {
            _ = try await directory.request(
                .decide(turn.id, approval: request.id, allow: allow), on: machine)
        }
    }
    private func send() {
        let message =
            submitting
            ?? RuntimeSubmission(
                workspace: workspace?.id, agent: actingAgent?.id, parent: current?.session == nil ? nil : current?.id,
                provider: provider, model: model.isEmpty ? nil : model, prompt: draft,
                taskID: task?.id ?? current?.submission.taskID)
        submitting = message
        run {
            do {
                let response = try await directory.request(.submit(message), on: machine)
                guard let turn = response.runs?.first else {
                    throw RuntimeFailure("Missing acknowledgement")
                }
                timeline.append(turn)
                submitting = nil
                draft = ""
            } catch let error as RuntimeFailure {
                submitting = nil
                throw error
            }
        }
    }
}
