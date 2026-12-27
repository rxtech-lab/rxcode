import RuntimeProtocol
import SwiftUI

enum AgentPage: String, CaseIterable, Identifiable {
    case schedules, hooks, history
    var id: Self { self }
    var title: LocalizedStringKey {
        switch self {
        case .schedules: "Scheduled Tasks"
        case .hooks: "Hooks"
        case .history: "Run History"
        }
    }
    var symbol: String {
        switch self {
        case .schedules: "calendar"
        case .hooks: "bolt"
        case .history: "clock"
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

struct RuntimeAgentPage: View {
    @Environment(\.dismiss) private var dismiss
    let machine: ExecutionMachine
    let agent: RuntimeAgent
    let page: AgentPage
    @State private var rules: [AgentAutomation] = []
    @State private var runs: [RuntimeRun] = []
    @State private var folders: [RuntimeWorkspace] = []
    @State private var editing: AgentAutomation?
    @State private var error: String?
    @State private var loading = false
    @State private var notice: LocalizedStringKey?
    @State private var successes = 0
    private var status: RuntimeStatus? { RuntimeDirectory.shared.statuses[machine.id] }
    private var unavailable: String? {
        if page == .history { return nil }
        if status?.supports(.agentAutomation) != true { return "This runtime does not support scheduled tasks and hooks." }
        if status?.allows(.agentAutomation) != true {
            return "Ask the administrator for Agents, Projects and Execute permissions in Device Access."
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            Group {
                if let unavailable {
                    ContentUnavailableView("Unavailable", systemImage: page.symbol, description: Text(unavailable))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if page == .history {
                    MachineConversations(machine: machine, runs: runs, agents: [agent], folders: folders)
                } else if rules.isEmpty {
                    ContentUnavailableView {
                        Label(page == .hooks ? "No hooks" : "No scheduled tasks", systemImage: page.symbol)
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
                if page != .history && !rules.isEmpty { ToolbarItem { add } }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sheet(item: $editing) { rule in
                RuntimeRuleEditor(machine: machine, agent: agent, folders: folders,
                    creating: !rules.contains { $0.id == rule.id }, rule: rule) { saved in
                    rules.removeAll { $0.id == rule.id }
                    if let saved { rules.append(saved) }
                    notice = saved == nil ? "Deleted" : "Saved"
                    successes += 1
                }
            }
            .task { await load() }
        }
        .runtimeOperation(busy: loading, error: $error)
        .runtimeFeedback(activity: nil, notice: $notice, successes: successes)
        .runtimeSize()
    }

    private var add: some View {
        Button(page == .hooks ? "New Hook" : "New Task", systemImage: "plus") {
            editing = AgentAutomation(agent: agent.id, trigger: page == .hooks ? .completed : .once,
                                      prompt: "", nextFire: Date.now.addingTimeInterval(3600))
        }
    }

    private func load() async {
        guard unavailable == nil else { return }
        loading = true
        defer { loading = false }
        let directory = RuntimeDirectory.shared
        do {
            if status?.allows(.projects) == true {
                folders = try await directory.request(.workspaces, on: machine).workspaces ?? []
            }
            if page == .history {
                let all = try await directory.request(.runs, on: machine).runs ?? []
                let parents = Set(all.compactMap { $0.submission.parent })
                runs = all.reversed().filter { $0.submission.agent == agent.id && !parents.contains($0.id) }
            } else {
                let all = try await directory.request(.automations(agent.id), on: machine).automations ?? []
                rules = all.filter { $0.trigger.isSchedule == (page == .schedules) }
            }
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
}

struct RuntimeRuleEditor: View {
    @Environment(\.dismiss) private var dismiss
    let machine: ExecutionMachine
    let agent: RuntimeAgent
    let folders: [RuntimeWorkspace]
    let creating: Bool
    @State var rule: AgentAutomation
    let saved: (AgentAutomation?) -> Void
    @State private var busy = false
    @State private var deleting = false
    @State private var error: String?
    private var schedule: Bool { rule.trigger.isSchedule }
    private var title: LocalizedStringKey {
        if schedule { return creating ? "New Task" : "Edit Task" }
        return creating ? "New Hook" : "Edit Hook"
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
                        "Only this agent’s runs in the selected workspace trigger the hook. Hook runs do not trigger other hooks.")
                }
                Section("Instructions") {
                    TextField("What should the agent do?", text: $rule.prompt, axis: .vertical).lineLimit(4...10)
                }
                if !creating {
                    Button(schedule ? "Delete Task…" : "Delete Hook…", role: .destructive) { deleting = true }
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
            .confirmationDialog(schedule ? "Delete task?" : "Delete hook?", isPresented: $deleting,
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
                _ = try await RuntimeDirectory.shared.request(
                    remove ? .removeAutomation(rule.id) : .saveAutomation(rule), on: machine)
                saved(remove ? nil : rule)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
