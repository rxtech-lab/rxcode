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
    private var actingAgent: RuntimeAgent? {
        agent ?? availableAgents.first { $0.id == selectedAgent }
    }
    @State private var receivedFiles = [UUID: URL]()
    @State private var timeline: [RuntimeRun] = []
    // While reconnecting, the transcript can render without giving the
    // composer, voice call or approval controls a session to act on.
    @State private var cachedTimeline: [RuntimeRun] = []
    @State private var loadedPersonalCache = false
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
    @State private var showingProjectFiles = false
    @State private var offline = false
    @State private var page: AgentPage?
    @State private var selection = AgentCapacity.chat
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
        requestScope == .agentChat ? agent : nil
    }

    /// A saved model belongs to the next message. Earlier turns retain the model
    /// they actually used, including when the new choice is the client's default.
    private var nextModel: RemoteAgentSelection {
        if let personalAgent, current == nil || current?.isPersonalAgentMessage == true {
            let profile = directory.agents[machine.id]?.first { $0.id == personalAgent.id } ?? personalAgent
            return .init(machineID: machine.id, client: profile.provider, model: profile.model)
        }
        return .init(machineID: machine.id, client: provider, model: model.isEmpty ? nil : model)
    }

    private var requiresClientUpdate: Bool {
        guard let current, current.isPersonalAgentMessage, current.submission.provider != nextModel.client else {
            return false
        }
        return status?.allows(.agentModelSwitching) != true
    }

    private var canRecoverInPlace: Bool {
        guard let current, current.needsAgentChatRecovery, status?.allows(.conversationHistory) == true else { return false }
        return status?.allows(.agentChatRecovery) == true
            || (status?.allows(.agentModelSwitching) == true && current.canRetryPersonalLaunch(model: nextModel.model))
    }

    var requestScope: RuntimeRequestScope {
        guard workspace == nil, initial?.submission.workspace == nil,
              agent != nil || initial?.submission.agent != nil else { return .standard }
        return .agentChat
    }

    func chatRequest(_ command: RuntimeCommand) async throws -> RuntimeReply {
        if let request { return try await request(command, machine) }
        return try await directory.request(command, on: machine, scope: requestScope)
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

    /// Older hosts reject a parent with no provider session. Leave the original
    /// conversation in Activity until the host accepts the new message.
    private var needsFreshChat: Bool {
        guard let personalAgent, let current, current.isPersonalAgentMessage, !current.isVoiceCall,
              current.submission.agent == personalAgent.id, current.submission.provider == nextModel.client,
              activeTurn == nil else { return false }
        return current.session?.isEmpty != false && !canRecoverInPlace
    }

    private var agentNotice: String? {
        if let connectionNotice { return connectionNotice }
        if requiresClientUpdate {
            return String(localized: "Update the Linux runtime to continue this chat with a different client.", bundle: .module)
        }
        guard needsFreshChat, canSubmit, submitting == nil else { return nil }
        return String(localized: "This session can’t resume. Your next message will start a new conversation.", bundle: .module)
    }

    private var canSubmit: Bool {
        if initial?.submission.delegatedBy != nil {
            guard status?.allows(.subagents) == true, let current, current.session != nil,
                  let agent, agent.id == current.submission.agent,
                  workspace?.id == current.submission.workspace else { return false }
        }
        let choice = nextModel
        guard initialized, directoryContact?.canChat != false, !busy, !offline, !requiresClientUpdate,
              status?.allows(.conversations) == true, status?.installed.contains(choice.client) == true else { return false }
        guard let current else { return true }
        if activeTurn != nil {
            return current.isPersonalAgentMessage && current.phase.active && current.conversationID != nil
                && choice.client == current.submission.provider
                && (choice.model == current.submission.model || status?.allows(.agentModelSwitching) == true)
                && status?.allows(.conversationHistory) == true && status?.allows(.agentFollowUps) == true
        }
        return current.session?.isEmpty == false || current.isVoiceCall || needsFreshChat || canRecoverInPlace
            || (current.isPersonalAgentMessage && choice.client != current.submission.provider)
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
                guard await prepareConversation() else { return }
                var loaded = directoryContact != nil || requestScope == .agentChat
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
                loadedPersonalCache = true
            }
            guard contact.canChat else { return false }
        }
        if request == nil, requestScope == .agentChat, machine.relay == nil {
            connectionFailure = RuntimeRequestScope.missingRelay.message
            initialized = false
            return false
        }
        guard !initialized else { return true }
        connectionFailure = nil
        if startingNewConversation {
            // Reconnecting must not send the new draft to the last conversation.
            offline = false
        } else if let contact = directoryContact {
            do {
                let paged = contact.status?.allows(.conversationHistory) == true
                let snapshot = try await RuntimeHistory().refreshed(paged: paged, request: chatRequest)
                try Task.checkCancellation()
                let history = try await snapshot.personalHistory(for: contact.agent, cached: cachedTimeline,
                                                                paged: paged, request: chatRequest)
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
        } else if let initial, requestScope == .agentChat {
            // A workspace summary can come from a direct connection. Use it
            // only as a reference and retrieve the actual chat over the relay.
            do {
                let history = try await RuntimeHistory.history(for: initial.conversationID ?? initial.id,
                    updating: [], paged: status?.allows(.conversationHistory) == true, request: chatRequest)
                try Task.checkCancellation()
                guard status?.allows(.conversations) == true else { return false }
                timeline = history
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
              directory.agents[machine.id]?.contains(where: { $0.id == contact.agent.id }) == true else { return }
        directory.agentHistory.save(timeline, machine: machine.id, agent: contact.agent)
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

    private func refresh(_ turn: RuntimeRun, incremental: Bool) async -> Bool {
        do {
            let history = try await RuntimeHistory.history(for: turn.conversationID ?? turn.id,
                updating: incremental ? timeline : [], paged: status?.allows(.conversationHistory) == true,
                request: chatRequest)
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

    private func send(_ text: String, id: UUID = UUID()) async -> Bool {
        guard canSubmit, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        // A retry must keep the original submission ID and prompt together.
        if let submitting, submitting.prompt != text { return false }
        let previousID = current?.id
        let parent = needsFreshChat ? nil : current
        let choice = nextModel
        var message = submitting ?? RuntimeSubmission(
            id: id, workspace: workspace?.id, agent: actingAgent?.id, parent: parent?.id,
            provider: choice.client, model: choice.model, prompt: text,
            taskID: task?.id ?? parent?.submission.taskID, delegatedBy: parent?.submission.delegatedBy,
            conversationID: status?.allows(.conversationHistory) == true ? parent?.conversationID : nil,
            permissionMode: status?.allows(.permissionModes) == true
                ? current?.submission.permissionMode ?? task?.agent.permissionMode?.runtimeOverride : nil)
        if submitting == nil, personalAgent != nil, status?.allows(.agentTools) == true {
            message.agentTools = true
        }
        submitting = message
        sendingAt = .now
        busy = true
        defer {
            sendingAt = nil
            busy = false
        }
        do {
            let response = try await chatRequest(.submit(message))
            guard let turn = response.runs?.first, turn.submission == message else {
                // Keep the original ID for retries when delivery is ambiguous.
                throw URLError(.badServerResponse)
            }
            guard status?.allows(.conversations) == true, initialized else { return false }
            startingNewConversation = false
            if !timeline.contains(where: { $0.id == turn.id }) {
                // Leave the old transcript and draft recoverable until the host accepts the new chat.
                if message.parent == nil, current?.id == previousID, needsFreshChat {
                    timeline = []
                }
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
