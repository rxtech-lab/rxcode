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

#if os(iOS)
extension EnvironmentValues {
    @Entry var runtimeProjectDestination: (@MainActor (PairedRuntimeSession, UUID, UUID?, ProjectTask?) -> AnyView)?
}

extension View {
    public func runtimeProjectChat<Destination: View>(
        @ViewBuilder _ content: @escaping @MainActor (PairedRuntimeSession, UUID, UUID?, ProjectTask?) -> Destination
    ) -> some View {
        environment(\.runtimeProjectDestination, { AnyView(content($0, $1, $2, $3)) })
    }
}
#endif

struct RuntimeChat: View {
    #if os(iOS)
    @Environment(\.runtimeProjectDestination) private var projectDestination
    #endif
    @Environment(\.remoteAgentCaller) private var caller
    let machine: ExecutionMachine
    let agent: RuntimeAgent?
    let workspace: RuntimeWorkspace?
    let initial: RuntimeRun?
    var task: ProjectTask?
    var availableAgents: [RuntimeAgent] = []
    var agentHeader: ((RemoteAgentChatActions?) -> AnyView)?
    /// A directory entry opens the latest personal chat. History links instead supply an exact turn.
    var directoryContact: RemoteAgentContact?
    var request: @MainActor (RuntimeCommand, ExecutionMachine) async throws -> RuntimeReply = {
        try await RuntimeDirectory.shared.request($0, on: $1)
    }
    var directory = RuntimeDirectory.shared
    @State private var selectedAgent: UUID?
    private var actingAgent: RuntimeAgent? {
        agent ?? availableAgents.first { $0.id == selectedAgent }
    }
    @State private var timeline: [RuntimeRun] = []
    // While reconnecting, the transcript can render without giving the
    // composer, voice call or approval controls a session to act on.
    @State private var cachedTimeline: [RuntimeRun] = []
    @State private var startingNewConversation = false
    @State private var personalChatID = UUID()
    @State private var draft = ""
    @State private var model = ""
    @State private var provider = RuntimeProvider.codex
    @State private var submitting: RuntimeSubmission?
    @State private var sendingAt: Date?
    @State private var busy = false
    @State private var errorMessage: String?
    @State private var changes: String?
    @State private var offline = false
    @State private var page: AgentPage?
    @State private var calling = false
    @State private var confirmingStop = false
    @State private var initialized = false
    @State private var connectionFailure: String?
    @State private var retry = 0
    @State private var helperApproval: RuntimeChatApproval?
    private var current: RuntimeRun? { timeline.last }
    private var activeTurn: RuntimeRun? { timeline.first { $0.phase.active } }
    private var status: RuntimeStatus? { directory.statuses[machine.id] }
    private var personalAgent: RuntimeAgent? {
        workspace == nil && initial?.submission.workspace == nil ? agent : nil
    }

    private var usesMobileAgentUI: Bool {
        #if os(iOS)
        personalAgent != nil
        #else
        false
        #endif
    }

    private var canStart: Bool {
        initialized && directoryContact?.canChat != false && !busy && !offline && activeTurn == nil && submitting == nil
            && initial?.submission.delegatedBy == nil
    }
    private var canSubmit: Bool {
        if initial?.submission.delegatedBy != nil {
            guard status?.allows(.subagents) == true, let current, current.session != nil,
                  let agent, agent.id == current.submission.agent,
                  workspace?.id == current.submission.workspace else { return false }
        }
        guard initialized, directoryContact?.canChat != false, !busy, !offline,
              status?.allows(.conversations) == true, status?.installed.contains(provider) == true else { return false }
        guard let current else { return true }
        if activeTurn != nil {
            return current.isPersonalAgentMessage && current.phase.active && current.conversationID != nil
                && status?.allows(.conversationHistory) == true && status?.allows(.agentFollowUps) == true
        }
        return current.session != nil || current.isVoiceCall
    }

    private func actions(for agent: RuntimeAgent) -> RemoteAgentChatActions {
        func open(_ item: AgentPage) -> (() -> Void)? {
            guard item.isAvailable(on: status) else { return nil }
            return { page = item }
        }
        return RemoteAgentChatActions(
            activity: (activeTurn ?? current)?.agentActivity ?? .idle,
            liveBrowserRunID: activeTurn?.isPersonalAgentMessage == true ? activeTurn?.id : nil,
            canStart: canStart,
            canCall: canStart && canSubmit && (!usesMobileAgentUI || (caller != nil && status?.canCallAgents == true)),
            call: { placeCall(to: agent) },
            newConversation: {
                personalChatID = UUID()
                startingNewConversation = true
                draft = ""
                timeline = []
                cachedTimeline = []
                provider = agent.provider
                model = agent.model ?? ""
            },
            history: { page = .history },
            subagents: open(.subagents), memory: open(.memory),
            schedules: open(.schedules), hooks: open(.hooks),
            makePage: { item in
                guard item.isAvailable(on: status) else { return nil }
                return RuntimeAgentPage(machine: machine, agent: agent, page: item, directory: directory,
                                        request: { try await request($0, machine) }, embedded: true)
            })
    }

    private func placeCall(to agent: RuntimeAgent) {
        guard let caller, personalAgent?.id == agent.id, status?.canCallAgents == true else {
            if !usesMobileAgentUI { calling = true }
            return
        }
        let contact = directoryContact ?? RemoteAgentContact(machine: machine, agent: agent, status: status, isConnected: true)
        caller(RemoteAgentCall(contact: contact, parent: current, request: { try await request($0, machine) }) { turn in
            guard initialized, current?.id == turn.submission.parent else { return }
            startingNewConversation = false
            timeline.append(turn)
            savePersonalHistory()
        })
    }

    var body: some View {
        #if os(iOS)
        if let projectDestination, let workspace, initial?.submission.delegatedBy == nil {
            let host = RemoteAgents.Machine(id: machine.id, name: machine.name, isConnected: directory.routes[machine.id] != nil)
            let session = PairedRuntimeSession(machine: host, directory: directory) { try await request($0, machine) }
            projectDestination(session, workspace.id, initial?.conversationID ?? initial?.id, task)
                .id("\(machine.id)/\(workspace.id)/\(initial?.id.uuidString ?? "new")")
        } else {
            runtimeChat
        }
        #else
        runtimeChat
        #endif
    }

    private var runtimeChat: some View {
        conversation
            .navigationTitle(usesMobileAgentUI ? "" : actingAgent?.name ?? workspace?.path ?? machine.name)
            .sensoryFeedback(.success, trigger: current?.id)
            .toolbar {
                if let agent, agentHeader == nil, !usesMobileAgentUI {
                    let controls = actions(for: agent)
                    ToolbarItem {
                        Button("Voice Chat", systemImage: "phone", action: controls.call)
                            .disabled(!controls.canCall)
                    }
                    ToolbarItem {
                        Menu {
                            Button("New Conversation", systemImage: "square.and.pencil", action: controls.newConversation)
                                .disabled(!controls.canStart)
                            ForEach(AgentPage.allCases) { item in
                                if item.isAvailable(on: status) {
                                    Button(item.title, systemImage: item.symbol) { page = item }
                                }
                            }
                        } label: { Label("Agent Actions", systemImage: "ellipsis.circle") }
                    }
                }
            }
            .runtimeCallPresentation(isPresented: $calling) {
                if let agent {
                    RuntimeVoiceCall(machine: machine, agent: agent, workspace: workspace, timeline: $timeline)
                }
            }
            .sheet(item: $page) { item in
                if let agent {
                    RuntimeAgentPage(machine: machine, agent: agent, page: item, directory: directory,
                                     request: { try await request($0, machine) })
                }
            }
            .sensoryFeedback(.selection, trigger: page) { $1 != nil }
            .confirmationDialog("Cancel this assignment?", isPresented: $confirmingStop, titleVisibility: .visible) {
                Button("Cancel Assignment", role: .destructive) { stopRun() }
                Button("Keep Working", role: .cancel) {}
            }
            .task(id: approvalScope) {
                helperApproval = nil
                guard let scope = approvalScope else { return }
                var history = RuntimeHistory()
                while !Task.isCancelled {
                    do {
                        history = try await history.refreshed(paged: status?.allows(.conversationHistory) == true) {
                            try await request($0, machine)
                        }
                        guard !Task.isCancelled, approvalScope == scope else { return }
                        helperApproval = RuntimeChatApproval.next(in: history.summaries, scope: scope)
                    } catch {
                        guard !Task.isCancelled else { return }
                        helperApproval = nil
                    }
                    try? await Task.sleep(for: .seconds(3))
                }
            }
            .task(id: [String(directoryContact?.canChat ?? true), String(directoryContact?.isConnected ?? true), String(retry)]) {
                guard await prepareConversation() else { return }
                var loaded = directoryContact != nil
                while !Task.isCancelled {
                    if loaded || current == nil {
                        try? await Task.sleep(for: .seconds(activeTurn == nil ? 3 : 1))
                    }
                    guard !Task.isCancelled, let turn = current else { continue }
                    loaded = await refresh(turn, incremental: loaded)
                    if !loaded { try? await Task.sleep(for: .seconds(1)) }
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

    /// Keep the same transcript and draft mounted as a cached contact comes online.
    private func prepareConversation() async -> Bool {
        if let contact = directoryContact {
            if contact.status?.allows(.conversations) == false {
                timeline = []
                cachedTimeline = []
                submitting = nil
                initialized = false
                return false
            }
            if !contact.canChat {
                if !timeline.isEmpty { cachedTimeline = timeline }
                timeline = []
                initialized = false
            }
            if !initialized, !startingNewConversation, cachedTimeline.isEmpty {
                let saved = await directory.agentHistory.load(machine: machine.id, agent: contact.agent)
                guard !Task.isCancelled else { return false }
                cachedTimeline = saved
            }
            guard contact.canChat else { return false }
        }
        guard !initialized else { return true }
        if startingNewConversation {
            // Reconnecting must not send the new draft to the last conversation.
            connectionFailure = nil
            offline = false
        } else if let contact = directoryContact {
            connectionFailure = nil
            do {
                let paged = contact.status?.allows(.conversationHistory) == true
                let fetch: RuntimeHistory.Request = { try await request($0, machine) }
                let snapshot = try await RuntimeHistory().refreshed(paged: paged, request: fetch)
                try Task.checkCancellation()
                let history = try await snapshot.personalHistory(for: contact.agent, cached: cachedTimeline,
                                                                paged: paged, request: fetch)
                guard !Task.isCancelled, status?.allows(.conversations) == true else { return false }
                timeline = history
                cachedTimeline = []
                offline = false
                if let latest = history.last {
                    directory.markRead(latest, on: machine.id)
                    savePersonalHistory()
                    if let submitting, history.contains(where: { $0.submission == submitting }) { self.submitting = nil }
                } else {
                    directory.agentHistory.remove(machine: machine.id, agent: contact.agent.id)
                }
            } catch {
                if !Task.isCancelled { connectionFailure = error.localizedDescription }
                return false
            }
        } else if let initial {
            timeline = [initial]
        }
        provider = current?.submission.provider ?? agent?.provider ?? status?.installed.first ?? .codex
        model = current?.submission.model ?? agent?.model ?? ""
        if let task, timeline.isEmpty, draft.isEmpty {
            draft = [task.title, task.details].filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
        initialized = true
        return true
    }

    private func savePersonalHistory() {
        guard let contact = directoryContact, status?.allows(.conversations) == true,
              directory.agents[machine.id]?.contains(where: {
                  $0.id == contact.agent.id && $0.provider == contact.agent.provider && $0.model == contact.agent.model
              }) == true else { return }
        directory.agentHistory.save(timeline, machine: machine.id, agent: contact.agent)
    }

    private var connectionNotice: String? {
        guard let contact = directoryContact else { return nil }
        if !contact.isConnected { return String(localized: "Reconnecting…", bundle: .module) }
        if !contact.canChat {
            return String(localized: "This device needs access to run conversations on \(contact.machineName).", bundle: .module)
        }
        return connectionFailure
    }

    private var reconnect: (() -> Void)? {
        guard let contact = directoryContact, !busy, !contact.isConnected || connectionFailure != nil else { return nil }
        return {
            if contact.isConnected {
                retry += 1
            } else {
                run { try await directory.refreshAgents(machine) }
            }
        }
    }

    private func refresh(_ turn: RuntimeRun, incremental: Bool) async -> Bool {
        do {
            let history = try await RuntimeHistory.history(for: turn.conversationID ?? turn.id,
                updating: incremental ? timeline : [], paged: status?.allows(.conversationHistory) == true,
                request: { try await request($0, machine) })
            guard !Task.isCancelled, current?.id == turn.id,
                  status?.allows(.conversations) == true, let latest = history.last else { return false }
            let changed = history.count != timeline.count || zip(history, timeline).contains { fresh, old in
                fresh.id != old.id || fresh.phase != old.phase || fresh.agentReadAt != old.agentReadAt
                    || fresh.events.last?.id != old.events.last?.id
            }
            timeline = history
            if changed { savePersonalHistory() }
            if latest.id != turn.id {
                provider = latest.submission.provider
                model = latest.submission.model ?? ""
            }
            if let submitting, history.contains(where: { $0.submission == submitting }) {
                self.submitting = nil
                if draft == submitting.prompt { draft = "" }
            }
            offline = false
            directory.markRead(latest, on: machine.id)
            return true
        } catch {
            if !Task.isCancelled {
                offline = true
                if status?.allows(.conversations) != true {
                    personalChatID = UUID()
                    draft = ""
                    timeline = []
                    cachedTimeline = []
                    submitting = nil
                }
            }
            return incremental
        }
    }

    private var approvalScope: RuntimeChatApproval.Scope? {
        guard initialized, !offline, directoryContact?.canChat != false, let personalAgent,
              initial?.submission.delegatedBy == nil, initial?.automationID == nil else { return nil }
        return .init(machine: machine.id, owner: personalAgent.id, status: status)
    }

    private var pendingApproval: RuntimeChatApproval? {
        if let turn = activeTurn, let approval = RuntimeChatApproval(turn) { return approval }
        guard let scope = approvalScope, helperApproval?.scope == scope else { return nil }
        return helperApproval
    }

    private var approvalAction: ((Bool) -> Void)? {
        guard let approval = pendingApproval, status?.allows(.approvals) == true else { return nil }
        return { allow in decide(approval, allow) }
    }

    private var conversation: some View {
        VStack(spacing: 0) {
            if let agentHeader, let agent {
                agentHeader(directoryContact?.canChat == false ? nil : actions(for: agent))
            } else if personalAgent == nil {
                HStack {
                    if let agent {
                        RuntimeAvatar(agent: agent, machine: machine, size: 30, activity: current?.agentActivity ?? .idle)
                    }
                    Label(machine.name, systemImage: "server.rack").font(.headline)
                    Spacer()
                    if offline && (agent == nil || workspace != nil) { Text("Offline · Reconnecting").foregroundStyle(.orange) }
                    if let workspace {
                        NavigationLink {
                            RuntimeFiles(machine: machine, workspace: workspace)
                        } label: {
                            Label("Files", systemImage: "folder").labelStyle(.iconOnly)
                        }
                        Button("Changes", systemImage: "arrow.triangle.branch") {
                            run {
                                let response = try await request(.changes(workspace.id), machine)
                                changes = String(decoding: response.data ?? Data(), as: UTF8.self)
                            }
                        }
                    }
                }.padding()
                Divider()
            }
            if let agent = personalAgent {
                let contact = directoryContact ?? RemoteAgentContact(machine: machine, agent: agent, status: status,
                    isConnected: !offline && directory.routes[machine.id] != nil)
                RuntimePersonalChat(contact: contact, actions: actions(for: agent),
                    messages: RuntimeRun.agentTranscript(initialized ? timeline : cachedTimeline,
                                                         pending: submitting, sendingAt: sendingAt),
                    isStreaming: activeTurn != nil, canSend: canSubmit,
                    pendingSubmission: submitting, approval: pendingApproval?.prompt,
                    approvalSource: pendingApproval?.source, decide: approvalAction,
                    offline: offline, busy: busy,
                    connectionNotice: connectionNotice, reconnect: reconnect,
                    missingProvider: status?.installed.contains(agent.provider) == false ? agent.provider.name : nil,
                    send: send, stop: interrupt) {
                    approvalControls
                    agentStatus(agent)
                }
                .id(personalChatID)
            } else {
                projectConversation
            }
        }
    }

    @ViewBuilder
    private func agentStatus(_ agent: RuntimeAgent) -> some View {
        if let connectionNotice {
            HStack {
                Text(connectionNotice)
                if let reconnect { Button("Retry", action: reconnect) }
            }.font(.callout).foregroundStyle(.secondary).padding(8)
        } else if offline {
            Label("Offline · Reconnecting", systemImage: "network.slash").foregroundStyle(.orange).padding(8)
        } else if status?.installed.contains(agent.provider) == false {
            Text("Install \(agent.provider.name) on \(machine.name) before sending.")
                .font(.callout).foregroundStyle(.orange).padding(8)
        }
    }

    @ViewBuilder
    private var approvalControls: some View {
        if let approval = pendingApproval {
            HStack {
                VStack(alignment: .leading) {
                    if let source = approval.source { Text(source).font(.headline).lineLimit(2) }
                    Text(approval.prompt.detail).textSelection(.enabled)
                }
                Spacer()
                if status?.allows(.approvals) == true {
                    Button("Deny", role: .destructive) { decide(approval, false) }
                    Button("Allow Once") { decide(approval, true) }.buttonStyle(.borderedProminent)
                }
            }.padding().disabled(busy || offline)
        }
    }

    private var projectConversation: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(timeline) { turn in
                        Text(turn.submission.prompt)
                            .padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 14))
                            .frame(maxWidth: .infinity, alignment: .trailing)
                        ForEach(turn.projectMessages.dropFirst()) { message in
                            RuntimeProjectReply(message: message, machineID: machine.id, workspace: workspace)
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
            approvalControls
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
                        .task { try? await RemoteAgents.loadModels(on: machine, directory: directory) }
                }
                HStack {
                    TextField("Message \(actingAgent?.name ?? machine.name)", text: $draft, axis: .vertical)
                        .lineLimit(1...6)
                        .disabled(submitting != nil)
                    if let turn = current, turn.phase.active {
                        Button("Interrupt", action: interrupt)
                    } else {
                        Button(submitting == nil ? "Send" : "Retry") {
                            Task { if await send(draft) { draft = "" } }
                        }
                            .buttonStyle(.borderedProminent)
                            .disabled(draft.isEmpty || !canSubmit)
                    }
                }
            }.padding().disabled(busy || offline)
        }
    }

    private func run(_ block: @escaping @MainActor () async throws -> Void) {
        busy = true
        Task {
            defer { busy = false }
            do { try await block() } catch { errorMessage = error.localizedDescription }
        }
    }
    private func decide(_ approval: RuntimeChatApproval, _ allow: Bool) {
        guard !busy, !offline, status?.allows(.approvals) == true,
              pendingApproval == approval, approval.prompt.expires > .now else { return }
        run {
            _ = try await request(approval.decision(allow: allow), machine)
            if helperApproval == approval { helperApproval = nil }
        }
    }
    private func interrupt() {
        if current?.submission.delegatedBy != nil { confirmingStop = true } else { stopRun() }
    }
    private func stopRun() {
        guard !busy, !offline, let turn = activeTurn else { return }
        run { _ = try await request(.interrupt(turn.id), machine) }
    }

    private func send(_ text: String) async -> Bool {
        guard canSubmit, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        // A retry must keep the original submission ID and prompt together.
        if let submitting, submitting.prompt != text { return false }
        let message = submitting ?? RuntimeSubmission(
            workspace: workspace?.id, agent: actingAgent?.id, parent: current?.id,
            provider: provider, model: model.isEmpty ? nil : model, prompt: text,
            taskID: task?.id ?? current?.submission.taskID, delegatedBy: current?.submission.delegatedBy,
            conversationID: status?.allows(.conversationHistory) == true ? current?.conversationID : nil,
            permissionMode: status?.allows(.permissionModes) == true
                ? current?.submission.permissionMode ?? task?.agent.permissionMode?.runtimeOverride : nil)
        submitting = message
        sendingAt = .now
        busy = true
        defer {
            sendingAt = nil
            busy = false
        }
        do {
            let response = try await request(.submit(message), machine)
            guard let turn = response.runs?.first, turn.submission == message else {
                // Keep the original ID for retries when delivery is ambiguous.
                throw URLError(.badServerResponse)
            }
            guard status?.allows(.conversations) == true, initialized else { return false }
            startingNewConversation = false
            if !timeline.contains(where: { $0.id == turn.id }) {
                guard current?.id == message.parent else { throw URLError(.badServerResponse) }
                timeline.append(turn)
                savePersonalHistory()
            }
            submitting = nil
            return true
        } catch {
            // The history poll may already have confirmed this exact delivery.
            if timeline.contains(where: { $0.submission == message }) { return true }
            if error is RuntimeFailure {
                submitting = nil
                if let current { _ = await refresh(current, incremental: false) }
            }
            errorMessage = error.localizedDescription
            return false
        }
    }
}
