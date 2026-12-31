import RuntimeProtocol
import RxAgentManagement
import RxCodeCore
import SwiftUI

extension RemoteAgents {
    /// On iPhone, keep the conversation in place while the runtime reconnects silently.
    public static var showsReconnectStatus: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom != .phone
        #else
        true
        #endif
    }
}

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
    /// Shows the agent's pages in place of the chat. Without it, they open in a sheet.
    var agentPage: ((AgentCapacity, RemoteAgentChatActions) -> AnyView)?
    /// A directory entry opens the latest personal chat. History links instead supply an exact turn.
    var directoryContact: RemoteAgentContact?
    var request: (@MainActor (RuntimeCommand, ExecutionMachine) async throws -> RuntimeReply)?
    var directory = RuntimeDirectory.shared
    /// Project chats use the same controls in the window detail and in a sheet.
    struct ProjectPresentation {
        let close: (() -> Void)?
    }
    var projectPresentation: ProjectPresentation?
    @State private var selectedAgent: UUID?
    var actingAgent: RuntimeAgent? {
        agent ?? availableAgents.first { $0.id == selectedAgent }
    }
    @State private var receivedFiles = [UUID: URL]()
    @State var timeline: [RuntimeRun] = []
    // While reconnecting, the transcript can render without giving the
    // composer, voice call or approval controls a session to act on.
    @State var cachedTimeline: [RuntimeRun] = []
    @State var loadedPersonalCache = false
    @State var startingNewConversation = false
    @State var personalChatID = UUID()
    @State var draft = ""
    @State var model = ""
    @State var provider = RuntimeProvider.codex
    @State var submitting: RuntimeSubmission?
    @State var sendingAt: Date?
    @State var busy = false
    @State var errorMessage: String?
    @State private var changes: String?
    @State private var showingProjectFiles = false
    @State private var showingGitHubAccess = false
    @State private var updatedGitHubMethod: RuntimeGitHubMethod?
    @State var offline = false
    @State private var page: AgentPage?
    @State private var selection = AgentCapacity.chat
    @State private var calling = false
    @State private var confirmingStop = false
    @State var initialized = false
    @State var connectionFailure: String?
    @State private var retry = 0
    @State private var helperApproval: RuntimeChatApproval?

    private var githubProject: RuntimeWorkspace? {
        guard var workspace, workspace.githubRepository != nil, status?.allows(.githubAccess) == true else { return nil }
        if let updatedGitHubMethod { workspace.githubMethod = updatedGitHubMethod }
        return workspace
    }

    private var usesMobileAgentUI: Bool {
        #if os(iOS)
        personalAgent != nil
        #else
        false
        #endif
    }

    private var agentNotice: String? {
        if let connectionNotice { return connectionNotice }
        if requiresClientUpdate {
            return String(localized: "Update the Linux runtime to continue this chat with a different client.", bundle: .module)
        }
        guard needsFreshChat, canSubmit, submitting == nil else { return nil }
        return String(localized: "This session can’t resume. Your next message will start a new conversation.", bundle: .module)
    }

    private func actions(for agent: RuntimeAgent) -> RemoteAgentChatActions {
        func open(_ item: AgentPage) -> (() -> Void)? {
            guard item.isAvailable(on: status) else { return nil }
            return { present(item) }
        }
        return RemoteAgentChatActions(
            activity: (activeTurn ?? current)?.agentActivity ?? .idle,
            liveBrowserRunID: activeTurn?.isPersonalAgentMessage == true ? activeTurn?.id : nil,
            canStart: canStart,
            canCall: canStart && canSubmit && !needsFreshChat && (!usesMobileAgentUI || (caller != nil && status?.canCallAgents == true)),
            call: { placeCall(to: agent) },
            newConversation: {
                selection = .chat
                personalChatID = UUID()
                startingNewConversation = true
                draft = ""
                timeline = []
                cachedTimeline = []
                provider = agent.provider
                model = agent.model ?? ""
            },
            history: { present(.history) },
            subagents: open(.subagents), memory: open(.memory),
            schedules: open(.schedules), hooks: open(.hooks),
            selection: visiblePage, show: { selection = $0 },
            makePage: { item in
                guard item.isAvailable(on: status) else { return nil }
                return RuntimeAgentPage(machine: machine, agent: agent, page: item, directory: directory,
                                        request: chatRequest, embedded: true)
            })
    }

    /// Events open in a sheet for every agent. The other pages stay in the agent's window when it has room for them.
    private func present(_ item: AgentPage) {
        if agentPage == nil || item == .hooks { page = item } else { selection = item.feature }
    }

    /// Without a connection or access, only the chat remains.
    private var visiblePage: AgentCapacity {
        guard agentPage != nil, directoryContact?.canChat != false,
              AgentPage(selection)?.isAvailable(on: status) != false else { return .chat }
        return selection
    }

    private func placeCall(to agent: RuntimeAgent) {
        guard let caller, personalAgent?.id == agent.id, status?.canCallAgents == true else {
            if !usesMobileAgentUI { calling = true }
            return
        }
        let contact = directoryContact ?? RemoteAgentContact(machine: machine, agent: agent, status: status, isConnected: true)
        caller(RemoteAgentCall(contact: contact, parent: current, request: chatRequest) { turn in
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
            let session = PairedRuntimeSession(machine: host, directory: directory, request: chatRequest)
            projectDestination(session, workspace.id, initial?.conversationID ?? initial?.id, task)
                .id("\(machine.id)/\(workspace.id)/\(initial?.id.uuidString ?? "new")")
        } else {
            runtimeChat
        }
        #else
        runtimeChat
        #endif
    }

    /// Terminals belong to a personal conversation, so they follow it across turns.
    private var terminalConversation: String? {
        guard personalAgent != nil, !startingNewConversation || !timeline.isEmpty,
              status?.allows(.agentTerminals) == true else { return nil }
        return (current ?? cachedTimeline.last)?.conversationID?.uuidString
    }

    @State private var cardSubmissionID: UUID?

    private var runtimeCardHost: JSONUIChatHost {
        let parent = current?.id
        return { message in
            guard message.target == .current else { throw JSONUIChatError.unavailable }
            return JSONUIChatDelivery("Current runtime conversation") { requestID in
                guard let parent, current?.id == parent, !needsFreshChat, !startingNewConversation,
                      canSubmit, submitting == nil || submitting?.id == requestID else { throw JSONUIChatError.stale }
                cardSubmissionID = requestID
                guard await send(message.text, id: requestID) else {
                    throw RuntimeFailure(errorMessage ?? "Message delivery was not confirmed.")
                }
            }
        }
    }

    private func agentMenu(_ controls: RemoteAgentChatActions) -> some View {
        Menu {
            if projectPresentation != nil {
                Button("Voice Chat", systemImage: "phone", action: controls.call)
                    .disabled(!controls.canCall)
            }
            Button("New Conversation", systemImage: "square.and.pencil", action: controls.newConversation)
                .disabled(!controls.canStart)
            ForEach(AgentPage.allCases) { item in
                if item.isAvailable(on: status) {
                    Button(item.title, systemImage: item.symbol) { page = item }
                }
            }
        } label: {
            Label("Agent Actions", systemImage: "ellipsis.circle")
        }
    }

    @ViewBuilder
    private var presentedConversation: some View {
        if projectPresentation != nil {
            conversation
        } else {
            conversation
                .navigationTitle(usesMobileAgentUI ? "" : actingAgent?.name ?? workspace?.path ?? machine.name)
                .toolbar {
                    if let agent, agentHeader == nil, !usesMobileAgentUI {
                        let controls = actions(for: agent)
                        ToolbarItem {
                            Button("Voice Chat", systemImage: "phone", action: controls.call)
                                .disabled(!controls.canCall)
                        }
                        ToolbarItem { agentMenu(controls) }
                    }
                }
        }
    }

    private var runtimeChat: some View {
        presentedConversation
            .agentTerminals(conversation: terminalConversation, isActive: activeTurn != nil) { command in
                guard let reply = try await chatRequest(.terminal(command)).terminal else {
                    throw RuntimeFailure("Missing terminal response")
                }
                return reply
            }
            .sensoryFeedback(.success, trigger: current?.id)
            .runtimeCallPresentation(isPresented: $calling) {
                if let agent {
                    RuntimeVoiceCall(machine: machine, agent: agent, workspace: workspace, timeline: $timeline)
                }
            }
            .sheet(item: $page) { item in
                if let agent {
                    RuntimeAgentPage(machine: machine, agent: agent, page: item, directory: directory,
                                     request: chatRequest)
                }
            }
            .jsonUIMiniAppPresentation()
            .environment(\.jsonUIChatHost, runtimeCardHost)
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
                        history = try await history.refreshed(paged: status?.allows(.conversationHistory) == true,
                                                              request: chatRequest)
                        guard !Task.isCancelled, approvalScope == scope else { return }
                        helperApproval = RuntimeChatApproval.next(in: history.summaries, scope: scope)
                    } catch {
                        guard !Task.isCancelled else { return }
                        helperApproval = nil
                    }
                    try? await Task.sleep(for: .seconds(3))
                }
            }
            .task(id: [String(directoryContact?.canChat ?? true), String(directoryContact?.isConnected ?? true),
                       String(machine.relay != nil), String(retry)]) {
                await followConversation()
            }
            .alert(
                "Request failed on \(machine.name)",
                isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
            .sheet(isPresented: $showingGitHubAccess) {
                if let workspace = githubProject {
                    RuntimeGitHubAccessSheet(workspace: workspace, machine: machine.name) { command in
                        let reply = try await chatRequest(command)
                        updatedGitHubMethod = reply.workspaces?.first?.githubMethod
                        return reply
                    }
                }
            }
            .onChange(of: workspace?.githubMethod) { updatedGitHubMethod = nil }
            .sheet(isPresented: $showingProjectFiles) {
                if let workspace {
                    NavigationStack {
                        RuntimeFiles(machine: machine, workspace: workspace)
                            .toolbar { Button("Done") { showingProjectFiles = false } }
                    }
                    .runtimeSize()
                }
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

    private var connectionNotice: String? {
        guard let contact = directoryContact else { return connectionFailure }
        if !contact.isConnected {
            return RemoteAgents.showsReconnectStatus ? String(localized: "Reconnecting…", bundle: .module) : nil
        }
        if !contact.canChat {
            return String(localized: "This device needs access to run conversations on \(contact.machineName).", bundle: .module)
        }
        return connectionFailure
    }

    private var reconnect: (() -> Void)? {
        if directoryContact == nil, connectionFailure != nil { return { retry += 1 } }
        guard let contact = directoryContact, !busy, !contact.isConnected || connectionFailure != nil else { return nil }
        return {
            if contact.isConnected {
                retry += 1
            } else {
                run { try await directory.refreshAgents(machine) }
            }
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
            } else if let projectPresentation, let workspace {
                RuntimeProjectHeader(workspace: workspace, machine: machine.name, offline: offline, close: projectPresentation.close) {
                    if let agent { agentMenu(actions(for: agent)).labelStyle(.iconOnly) }
                    projectActions(workspace)
                }
                Divider()
            } else if personalAgent == nil {
                HStack {
                    if let agent {
                        RuntimeAvatar(agent: agent, machine: machine, size: 30, activity: current?.agentActivity ?? .idle)
                    }
                    Label(machine.name, systemImage: "server.rack").font(.headline)
                    Spacer()
                    if offline && RemoteAgents.showsReconnectStatus && (agent == nil || workspace != nil) {
                        Text("Offline · Reconnecting").foregroundStyle(.orange)
                    }
                    if let workspace {
                        projectActions(workspace)
                    }
                }.padding()
                Divider()
            }
            if let agent = personalAgent {
                let contact = directoryContact ?? RemoteAgentContact(machine: machine, agent: agent, status: status,
                    isConnected: !offline && directory.routes[machine.id] != nil)
                let actions = actions(for: agent)
                let covered = visiblePage != .chat
                let history = initialized ? timeline : cachedTimeline
                RuntimePersonalChat(contact: contact, directory: directory, actions: actions,
                    draftConversationID: history.last?.conversationID ?? history.first?.id,
                    draftReady: initialized || loadedPersonalCache || startingNewConversation,
                    messages: RuntimeRun.agentTranscript(history,
                                                         pending: submitting, sendingAt: sendingAt, files: receivedFiles),
                    isStreaming: activeTurn != nil, canSend: canSubmit, needsFreshChat: needsFreshChat,
                    pendingSubmission: submitting, cardSubmissionID: cardSubmissionID,
                    approval: pendingApproval?.prompt,
                    approvalSource: pendingApproval?.source, decide: approvalAction,
                    offline: offline, busy: busy,
                    connectionNotice: agentNotice, reconnect: reconnect,
                    missingProvider: status?.installed.contains(agent.provider) == false ? agent.provider.name : nil,
                    send: { await send($0) }, stop: interrupt) {
                    approvalControls
                    agentStatus(agent)
                }
                .id(personalChatID)
                #if os(iOS)
                .environment(\.runtimeAgentFiles, Set(receivedFiles.values.map(\.path)))
                #endif
                .task(id: RuntimeChatFiles.fetchKey(history, online: initialized && !offline)) {
                    guard initialized, !offline, status?.allows(.agentTools) == true else { return }
                    for run in history {
                        for file in run.events.flatMap({ $0.delivery?.files ?? [] }) where receivedFiles[file.id] == nil {
                            do {
                                let url = try await RuntimeChatFiles.download(file, run: run.id, machine: machine.id, request: chatRequest)
                                try Task.checkCancellation()
                                receivedFiles[file.id] = url
                            } catch {
                                if Task.isCancelled { return }
                                errorMessage = error.localizedDescription
                            }
                        }
                    }
                }
                // Stays in place under a page, so its draft and scroll position survive.
                .opacity(covered ? 0 : 1)
                .disabled(covered)
                .accessibilityHidden(covered)
                .overlay {
                    if covered, let agentPage {
                        agentPage(selection, actions).id(selection).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                #if os(macOS)
                .onChange(of: covered) { if covered { NSApp.keyWindow?.makeFirstResponder(nil) } }
                #endif
            } else {
                projectConversation
            }
        }
    }

    @ViewBuilder
    private func projectActions(_ workspace: RuntimeWorkspace) -> some View {
        if githubProject != nil {
            Button("GitHub Access", systemImage: "key") { showingGitHubAccess = true }
                .labelStyle(.iconOnly)
                .help("GitHub Access")
                .disabled(offline)
        }
        if projectPresentation != nil {
            Button("Files", systemImage: "folder") { showingProjectFiles = true }
        } else {
            NavigationLink {
                RuntimeFiles(machine: machine, workspace: workspace)
            } label: {
                Label("Files", systemImage: "folder").labelStyle(.iconOnly)
            }
        }
        Button("Changes", systemImage: "arrow.triangle.branch") {
            run {
                let response = try await chatRequest(.changes(workspace.id))
                changes = String(decoding: response.data ?? Data(), as: UTF8.self)
            }
        }
    }

    @ViewBuilder
    private func agentStatus(_ agent: RuntimeAgent) -> some View {
        if let connectionNotice = agentNotice {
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
            projectTranscript
            if projectPresentation != nil {
                if let approval = pendingApproval {
                    RuntimeProjectApproval(approval: approval.prompt, decide: approvalAction)
                        .id(approval.prompt.id)
                        .disabled(busy || offline)
                        .padding(.horizontal, 18)
                        .padding(.top, 8)
                }
            } else {
                approvalControls
                Divider()
            }
            VStack(spacing: 10) {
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
                projectInput
            }
            .padding(.horizontal, projectPresentation == nil ? 16 : 18)
            .padding(.top, 12)
            .padding(.bottom, 16)
            .disabled(busy || offline)
        }
    }

    private var projectTranscript: some View {
        RuntimeProjectTranscript(
            timeline: timeline,
            machineID: machine.id,
            workspace: workspace,
            emptyDescription: actingAgent?.name ?? workspace?.path ?? machine.name,
            showsDecisions: projectPresentation != nil,
            horizontalPadding: projectPresentation == nil ? 16 : 20
        )
    }

    @ViewBuilder
    private var projectInput: some View {
        if projectPresentation != nil {
            RuntimeProjectComposer(recipient: actingAgent?.name ?? machine.name, draft: $draft,
                retry: submitting != nil, canSubmit: canSubmit,
                interrupt: current?.phase.active == true ? { interrupt() } : nil, send: sendDraft)
        } else {
            HStack {
                TextField("Message \(actingAgent?.name ?? machine.name)", text: $draft, axis: .vertical)
                    .lineLimit(1...6)
                    .disabled(submitting != nil)
                if let turn = current, turn.phase.active {
                    Button("Interrupt", action: interrupt)
                } else {
                    Button(submitting == nil ? "Send" : "Retry", action: sendDraft)
                        .buttonStyle(.borderedProminent)
                        .disabled(draft.isEmpty || !canSubmit)
                }
            }
        }
    }

    private func sendDraft() {
        Task { if await send(draft) { draft = "" } }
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
            _ = try await chatRequest(approval.decision(allow: allow))
            if helperApproval == approval { helperApproval = nil }
        }
    }
    private func interrupt() {
        if current?.submission.delegatedBy != nil { confirmingStop = true } else { stopRun() }
    }
    private func stopRun() {
        guard !busy, !offline, let turn = activeTurn else { return }
        run { _ = try await chatRequest(.interrupt(turn.id)) }
    }
}
