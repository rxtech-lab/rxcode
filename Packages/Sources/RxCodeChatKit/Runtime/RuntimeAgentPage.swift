import RuntimeProtocol
import SwiftUI

enum AgentPage: String, CaseIterable, Identifiable {
    case subagents, memory, schedules, hooks, history
    var id: Self { self }

    func isAvailable(on status: RuntimeStatus?) -> Bool {
        guard let status else { return false }
        switch self {
        case .subagents: return status.allows(.subagents)
        case .memory:
            return status.allows(.agents) && (status.allows(.agentMemory) ||
                (!status.supports(.agentMemory) && status.allows(.agentProfiles) && status.allows(.manageAgents)))
        case .schedules, .hooks: return status.allows(.agentAutomation)
        case .history: return status.allows(.conversations)
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .subagents: "Subagents"
        case .memory: "Memory"
        case .schedules: "Schedules"
        case .hooks: "Events"
        case .history: "Activity"
        }
    }
    var symbol: String {
        switch self {
        case .subagents: "person.2"
        case .memory: "brain"
        case .schedules: "calendar"
        case .hooks: "bell"
        case .history: "clock"
        }
    }

    func conversations(for agent: UUID, in summaries: [RuntimeConversation]) -> [RuntimeConversation] {
        summaries.filter { conversation in
            let run = conversation.latest
            return switch self {
            case .subagents: run.submission.delegatedBy == agent
            case .history: run.submission.delegatedBy == nil && run.submission.agent == agent
            default: false
            }
        }
    }
}

extension AgentAutomation.Trigger {
    var label: LocalizedStringKey {
        switch self {
        case .once: "Once"
        case .hourly: "Hourly"
        case .daily: "Daily"
        case .weekly: "Weekly"
        case .completed: "Run completed"
        case .failed: "Run failed"
        case .interrupted: "Run interrupted"
        case .changes: "Working copy dirty after run"
        }
    }
}

typealias RuntimeAgentRequest = @MainActor (RuntimeCommand) async throws -> RuntimeReply

struct RuntimeAgentPage: View {
    @Environment(\.dismiss) private var dismiss
    let machine: ExecutionMachine
    let agent: RuntimeAgent
    let page: AgentPage
    let directory: RuntimeDirectory
    let request: RuntimeAgentRequest
    var embedded = false
    @State private var rules: [AgentAutomation] = []
    @State private var history = RuntimeHistory()
    @State private var runRevision = 0
    @State private var folders: [RuntimeWorkspace] = []
    @State private var editing: AgentAutomation?
    @State private var profiles: [RuntimeAgent] = []
    @State private var memoryDraft: RuntimeAgent?
    @State private var assigning = false
    @State private var error: String?
    @State private var loading = false
    @State private var notice: LocalizedStringKey?
    @State private var successes = 0
    private var status: RuntimeStatus? { directory.statuses[machine.id] }
    private var profile: RuntimeAgent? { profiles.first { $0.id == agent.id } }
    private var conversations: [RuntimeConversation] {
        page.conversations(for: agent.id, in: history.summaries)
    }
    private var hasActiveAssignment: Bool {
        page == .subagents && conversations.contains { $0.latest.phase.active }
    }
    private var helpers: [RuntimeAgent] {
        profiles.filter { $0.id != agent.id && status?.installed.contains($0.provider) == true }
    }

    var body: some View {
        AgentPageNavigation(embedded: embedded) {
            Group {
                if !page.isAvailable(on: status) {
                    ContentUnavailableView("Unavailable", systemImage: page.symbol,
                        description: Text("Check this runtime’s version and your permissions in Device Access."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if page == .memory {
                    memory
                } else if page == .subagents && conversations.isEmpty {
                    ContentUnavailableView {
                        Label("No Subagents Yet", systemImage: page.symbol)
                    } description: {
                        if helpers.isEmpty {
                            Text("Create another agent on \(machine.name) with an installed coding client to assign work.")
                        } else {
                            Text("Assign a task to another agent on \(machine.name) and follow its progress here.")
                        }
                    } actions: { if !helpers.isEmpty { assign.buttonStyle(.glassProminent) } }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if page == .history || page == .subagents {
                    MachineConversations(machine: machine, agents: page == .history ? [agent] : profiles,
                                         folders: folders, summaries: conversations, title: page.title, directory: directory, request: request)
                } else if rules.isEmpty {
                    ContentUnavailableView {
                        Label(page == .hooks ? "No Events Yet" : "No scheduled tasks", systemImage: page.symbol)
                    } description: {
                        Text(page == .hooks ? "Run a follow-up when this agent finishes work." :
                                "Start a task on Linux even when your devices are offline.")
                    } actions: { add.buttonStyle(.glassProminent) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(rules) { rule in
                        Button { editing = rule } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(rule.prompt).lineLimit(2)
                                HStack {
                                    Text(rule.trigger.label)
                                    if !rule.enabled { Text("Off") }
                                    else if rule.trigger.isSchedule { Text(rule.nextFire, format: .dateTime) }
                                }.font(.callout).foregroundStyle(.secondary)
                                if let issue = rule.lastError { Text(issue).foregroundStyle(.orange) }
                            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle(page.title)
            .toolbar {
                ToolbarItem { Button("Refresh", systemImage: "arrow.clockwise") { Task { await load() } } }
                if page.isAvailable(on: status) {
                    if page == .memory, let profile, profile.memory?.isEmpty == false {
                        ToolbarItem { Button("Edit", systemImage: "pencil") { memoryDraft = profile } }
                    } else if page == .subagents && !conversations.isEmpty {
                        ToolbarItem { assign }
                    } else if !rules.isEmpty { ToolbarItem { add } }
                }
                if !embedded {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
            }
            .sheet(item: $memoryDraft) { draft in
                RuntimeMemoryEditor(agent: draft, machine: machine, directory: directory, request: request) { saved in
                    profiles = [saved]
                    notice = saved.memory == nil ? "Memory cleared" : "Memory saved"
                    successes += 1
                }
            }
            .sheet(isPresented: $assigning) {
                RuntimeAssignmentEditor(machine: machine, owner: agent, helpers: helpers, folders: folders,
                                        request: request) { run in
                    // A poll that started before submission can still be in flight.
                    runRevision += 1
                    history.accepted(run)
                    notice = "Task assigned"
                    successes += 1
                }
            }
            .sheet(item: $editing) { rule in
                RuntimeRuleEditor(machine: machine, agent: agent, folders: folders,
                    creating: !rules.contains { $0.id == rule.id }, rule: rule, request: request) { saved in
                    rules.removeAll { $0.id == rule.id }
                    if let saved {
                        rules.append(saved)
                        rules.sort { $0.nextFire < $1.nextFire }
                    }
                    notice = saved == nil ? "Deleted" : "Saved"
                    successes += 1
                }
            }
            .task { await load() }
            .task(id: hasActiveAssignment) {
                while hasActiveAssignment {
                    do {
                        try await Task.sleep(for: .seconds(3))
                        if !loading && !assigning { try await refreshRuns() }
                    } catch {
                        if !Task.isCancelled { self.error = error.localizedDescription }
                        return
                    }
                }
            }
            .sensoryFeedback(.selection, trigger: assigning) { $1 }
            .sensoryFeedback(.selection, trigger: memoryDraft?.id) { $1 != nil }
            .sensoryFeedback(.selection, trigger: editing?.id) { $1 != nil }
        }
        .runtimeOperation(busy: loading, error: $error)
        .runtimeFeedback(activity: nil, notice: $notice, successes: successes)
        .runtimeSize()
    }

    @ViewBuilder private var memory: some View {
        if let profile, let text = profile.memory, !text.isEmpty {
            ScrollView {
                MarkdownContentView(text: text)
                    .frame(maxWidth: .infinity, alignment: .leading).padding()
            }
        } else {
            ContentUnavailableView {
                Label("No Memory Yet", systemImage: page.symbol)
            } description: {
                Text("Save facts and preferences that \(agent.name) should remember on \(machine.name).")
            } actions: {
                if let profile {
                    Button("Add Memory", systemImage: "plus") { memoryDraft = profile }.buttonStyle(.glassProminent)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var assign: some View {
        Button("Assign Task", systemImage: "plus") { assigning = true }.disabled(helpers.isEmpty)
    }

    private var add: some View {
        Button(page == .hooks ? "New Event" : "New Task", systemImage: "plus") {
            editing = AgentAutomation(agent: agent.id, trigger: page == .hooks ? .completed : .once,
                                      prompt: "", nextFire: Date.now.addingTimeInterval(3600))
        }
    }

    private func load() async {
        guard page.isAvailable(on: status) else { return }
        loading = true
        defer { loading = false }
        do {
            if page == .memory || page == .subagents {
                profiles = try await request(.agents).agents ?? []
                guard profile != nil else { throw RuntimeFailure("This agent is no longer available.") }
            }
            if page == .memory { return }
            if status?.allows(.projects) == true {
                folders = try await request(.workspaces).workspaces ?? []
            }
            if page == .history || page == .subagents {
                try await refreshRuns()
            } else {
                let all = try await request(.automations(agent.id)).automations ?? []
                rules = all.filter { $0.agent == agent.id && $0.trigger.isSchedule == (page == .schedules) }
                    .sorted { $0.nextFire < $1.nextFire }
            }
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }

    private func refreshRuns() async throws {
        runRevision += 1
        let revision = runRevision
        let snapshot = try await history.refreshed(paged: status?.allows(.conversationHistory) == true, request: request)
        try Task.checkCancellation()
        guard revision == runRevision, page.isAvailable(on: status) else { return }
        history = snapshot
    }
}

struct RuntimeRuleEditor: View {
    @Environment(\.dismiss) private var dismiss
    let machine: ExecutionMachine
    let agent: RuntimeAgent
    let folders: [RuntimeWorkspace]
    let creating: Bool
    @State var rule: AgentAutomation
    let request: RuntimeAgentRequest
    let saved: (AgentAutomation?) -> Void
    @State private var busy = false
    @State private var deleting = false
    @State private var error: String?
    private var schedule: Bool { rule.trigger.isSchedule }
    private var title: LocalizedStringKey {
        if schedule { return creating ? "New Task" : "Edit Task" }
        return creating ? "New Event" : "Edit Event"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Agent", value: agent.name)
                    LabeledContent("Run on", value: machine.name)
                    Picker("Workspace", selection: $rule.workspace) {
                        Text("Agent folder").tag(nil as UUID?)
                        ForEach(folders) { folder in
                            Text(URL(filePath: folder.path).lastPathComponent).tag(Optional(folder.id))
                        }
                    }.onChange(of: rule.workspace) {
                        if rule.workspace == nil && rule.trigger == .changes { rule.trigger = .completed }
                    }
                    Toggle("Enabled", isOn: $rule.enabled)
                }
                Section {
                    Picker(schedule ? "Repeat" : "Event", selection: $rule.trigger) {
                        ForEach(AgentAutomation.Trigger.allCases.filter { $0.isSchedule == schedule }, id: \.self) {
                            Text($0.label).tag($0).disabled($0 == .changes && rule.workspace == nil)
                        }
                    }
                    if schedule {
                        DatePicker("Next run", selection: $rule.nextFire)
                            .environment(\.timeZone, TimeZone(identifier: rule.timeZone) ?? .current)
                        LabeledContent("Time zone", value: rule.timeZone)
                    }
                } footer: {
                    Text(schedule ? "Missed runs are combined into one when Linux comes back online." :
                        "Only this agent’s runs in the selected workspace trigger a follow-up. Follow-ups cannot trigger other events.")
                }
                Section("Instructions") {
                    TextField("What should the agent do?", text: $rule.prompt, axis: .vertical).lineLimit(4...10)
                }
                if !creating {
                    Button(schedule ? "Delete Task…" : "Delete Event…", role: .destructive) { deleting = true }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(creating ? "Create" : "Save") { save(false) }
                        .disabled(rule.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .confirmationDialog(schedule ? "Delete task?" : "Delete event?", isPresented: $deleting,
                                titleVisibility: .visible) {
                Button("Delete", role: .destructive) { save(true) }
            }
        }
        .runtimeOperation(busy: busy, error: $error)
        .runtimeSize()
    }

    private func save(_ remove: Bool) {
        busy = true
        rule.lastError = nil
        Task {
            defer { busy = false }
            do {
                _ = try await request(remove ? .removeAutomation(rule.id) : .saveAutomation(rule))
                saved(remove ? nil : rule)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
