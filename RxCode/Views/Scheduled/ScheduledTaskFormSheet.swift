import RxCodeCore
import SwiftUI

/// Creates or edits a scheduled task: optional project, name, model, prompt, and cron
/// schedule, with a live preview of the next runs. Created with AI, it first
/// asks for a description and opens the form on the suggestion agent's draft.
struct ScheduledTaskFormSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let isNew: Bool
    /// Set when confirming an agent's `ide__create_scheduled_task` proposal:
    /// receives the task to add, or `nil` on cancel, instead of the sheet
    /// saving directly.
    let onConfirm: ((ScheduledTask?) -> Void)?
    @State private var draft: ScheduledTask
    /// Whether the AI describe step is showing instead of the form.
    @State private var isDescribing: Bool
    @State private var draftPrompt = ""
    @State private var isGeneratingDraft = false
    @State private var draftError: String?
    /// The form holds a draft generated from `draftPrompt`, so the describe
    /// step can return to it without regenerating.
    @State private var hasGeneratedDraft = false
    @State private var suggestionAgent: GeneralAIModel = .taskAgent
    @State private var isEditingSchedule = false

    init(
        task: ScheduledTask,
        isNew: Bool,
        mode: TaskCreationMode? = nil,
        onConfirm: ((ScheduledTask?) -> Void)? = nil
    ) {
        self.isNew = isNew
        self.onConfirm = onConfirm
        _draft = State(initialValue: task)
        _isDescribing = State(initialValue: isNew && onConfirm == nil && mode == .ai)
    }

    private var isProposal: Bool { onConfirm != nil }

    private var title: LocalizedStringKey {
        if isProposal { return "Add Scheduled Task?" }
        return isNew ? "New Scheduled Task" : "Edit Scheduled Task"
    }

    private var saveTitle: LocalizedStringKey {
        if isProposal { return "Add" }
        return isNew ? "Create" : "Save"
    }

    private var trimmedName: String {
        draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedPrompt: String {
        draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var parseResult: Result<CronExpression, CronExpression.ParseError> {
        Result { () throws(CronExpression.ParseError) in try CronExpression(draft.cronExpression) }
    }

    private var canSave: Bool {
        !trimmedName.isEmpty && !trimmedPrompt.isEmpty
            && projectIsValid
            && (draft.dueAt != nil || (try? parseResult.get()) != nil)
    }

    private var canGenerateDraft: Bool {
        !isGeneratingDraft
            && !draftPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && projectIsValid
    }

    /// No project is a valid choice; a chosen one must still exist.
    private var projectIsValid: Bool {
        guard let projectId = draft.projectId else { return !draft.isPetProgressCheck }
        return appState.projects.contains { $0.id == projectId }
    }

    var body: some View {
        NavigationStack {
            Group {
                if isDescribing {
                    describeForm
                } else {
                    editForm
                }
            }
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { cancel() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isDescribing {
                        Button {
                            Task { await generateDraft() }
                        } label: {
                            HStack(spacing: 6) {
                                if isGeneratingDraft {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "sparkles")
                                }
                                Text("Generate Draft")
                            }
                        }
                        .disabled(!canGenerateDraft)
                        .accessibilityIdentifier("scheduled-task-generate")
                    } else {
                        Button(saveTitle) { save() }
                            .disabled(!canSave)
                    }
                }
            }
        }
        .frame(width: 520, height: 580)
        .sheet(isPresented: $isEditingSchedule) {
            CronScheduleEditorSheet(expression: draft.cronExpression, projectId: draft.projectId) {
                draft.cronExpression = $0
            }
            .environment(appState)
        }
        .onAppear {
            appState.refreshLocalModelCatalogs()
            suggestionAgent = appState.generalAIModel()
        }
        .interactiveDismissDisabled(isProposal)
        // Settles the proposal however the sheet closes; a no-op after Add.
        .onDisappear { onConfirm?(nil) }
    }

    /// The AI flow's first step: what the task should do and when.
    private var describeForm: some View {
        Form {
            Section {
                projectPicker
            } footer: {
                projectFooter
            }

            Section {
                TextEditor(text: $draftPrompt)
                    .font(.system(size: 13))
                    .frame(minHeight: 160)
                    .scrollContentBackground(.hidden)
                    .disabled(isGeneratingDraft)
                    .accessibilityIdentifier("scheduled-task-describe")
                HStack {
                    if hasGeneratedDraft {
                        Button {
                            isDescribing = false
                        } label: {
                            Label("Back to Draft", systemImage: "chevron.right")
                        }
                        .disabled(isGeneratingDraft)
                        .help("Return to the current draft without regenerating it")
                        .accessibilityIdentifier("scheduled-task-back-to-draft")
                    }

                    Spacer()

                    Text("AI model")
                    SuggestionAgentMenu(agent: $suggestionAgent)
                        .disabled(isGeneratingDraft)
                        .accessibilityIdentifier("scheduled-task-suggestion-model")
                }
            } header: {
                Text("Description")
            } footer: {
                if let draftError {
                    Text(draftError)
                        .foregroundStyle(ClaudeTheme.statusError)
                } else {
                    Text("Describe what should run and when, like \"every weekday at 9:00, check for outdated dependencies\".")
                }
            }
        }
        .formStyle(.grouped)
    }

    private var editForm: some View {
        Form {
            if isProposal {
                Section {
                    Label("An agent proposed this scheduled task from chat. Review it, then add it or cancel.", systemImage: "sparkles")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else if hasGeneratedDraft {
                Section {
                    if let draftError {
                        Label(draftError, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(ClaudeTheme.statusWarning)
                    }
                    HStack {
                        Label("Drafted by AI from your description.", systemImage: "sparkles")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            draftError = nil
                            isDescribing = true
                        } label: {
                            Label("Revise", systemImage: "chevron.left")
                        }
                        .help("Go back to the description and generate a new draft")
                        .accessibilityIdentifier("scheduled-task-revise")
                    }
                }
            }
            Section {
                if draft.resolvedPetScheduleKind == .reminder {
                    LabeledContent("Type", value: "Pet reminder · No project")
                } else {
                    projectPicker
                }
                TextField("Name", text: $draft.name, prompt: Text("Daily dependency check"))
                if !draft.isPetSchedule {
                    LabeledContent("Model") { modelMenu }
                }
                Toggle("Enabled", isOn: $draft.isEnabled)
            } footer: {
                if draft.resolvedPetScheduleKind == .reminder {
                    Text("General reminders are independent of projects.")
                } else { projectFooter }
            }

            Section(draft.resolvedPetScheduleKind == .reminder ? "Reminder text" : (draft.isPetSchedule ? "Request (context only)" : "Prompt")) {
                TextEditor(text: $draft.prompt)
                    .font(.system(size: 13))
                    .frame(minHeight: 100)
                    .scrollContentBackground(.hidden)
            }

            Section {
                if draft.dueAt != nil {
                    DatePicker("Run Once", selection: Binding(get: { draft.dueAt ?? .now }, set: { draft.dueAt = $0 }), displayedComponents: [.date, .hourAndMinute])
                        .environment(\.timeZone, TimeZone(identifier: draft.timeZoneIdentifier ?? "") ?? .current)
                    Text("Timezone: \(draft.timeZoneIdentifier ?? TimeZone.current.identifier). Overdue tasks run once after launch or wake. A claimed task is not repeated after interruption.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                HStack {
                    Text(draft.cronExpression)
                        .font(.system(size: 13, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer()
                    Button("Edit Schedule…", systemImage: "calendar.badge.clock") {
                        isEditingSchedule = true
                    }
                    .accessibilityIdentifier("scheduled-task-edit-schedule")
                }
                parsedSchedulePreview
                }
            } header: {
                Text("Schedule")
            } footer: {
                Text("Times use your local time zone.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if draft.isPetSchedule {
                Section(draft.resolvedPetScheduleKind == .reminder ? "Pet Reminder" : "Pet Report") {
                    if draft.resolvedPetScheduleKind == .reminder {
                        Text("At the due time, the pet delivers this reminder text as a caption and spoken notification according to Pet & Voice preferences. No project is checked and no agent is dispatched. Muting the microphone does not silence notifications.")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("This check reads observed task-board and thread activity. It does not dispatch an agent or execute the request as project actions. Captions and speech follow Pet & Voice notification preferences. Muting pet audio delivers captions only.")
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
            Section {
                Picker("When a run finishes", selection: $draft.notification) {
                    ForEach(ScheduledTaskNotification.allCases, id: \.self) { option in
                        Text(option.title).tag(option)
                    }
                }
                .accessibilityIdentifier("scheduled-task-notification")
            } header: {
                Text("Notification")
            } footer: {
                notificationFooter
            }
            }
        }
        .formStyle(.grouped)
    }

    private var notificationFooter: some View {
        Group {
            if draft.notification != .none, !appState.isSignedIn {
                Text("Sign in to Flowcy under Settings → Flowcy to send email notifications.")
                    .foregroundStyle(ClaudeTheme.statusWarning)
            } else {
                switch draft.notification {
                case .none:
                    Text("No email is sent when a run finishes.")
                case .agentDecides:
                    Text("The agent emails you only when the result needs your attention.")
                case .completionReport:
                    Text("Every run emails you its final summary as a completion report.")
                }
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    /// Asks the suggestion agent for a name, prompt, and schedule, then shows
    /// them in the form for review. Without an answer the description becomes
    /// the prompt, so nothing typed is lost.
    private func generateDraft() async {
        let source = String(draftPrompt.trimmingCharacters(in: .whitespacesAndNewlines).prefix(30_000))
        guard canGenerateDraft else { return }
        isGeneratingDraft = true
        draftError = nil
        defer { isGeneratingDraft = false }
        if let suggestion = await appState.suggestScheduledTaskDraft(source: source, projectId: draft.projectId) {
            draft.name = suggestion.name.trimmingCharacters(in: .whitespacesAndNewlines)
            draft.prompt = suggestion.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            draft.cronExpression = suggestion.cronExpression.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            draft.name = TaskTitleSuggestion.fallback(from: source)
            draft.prompt = source
            draftError = String(localized: "The suggestion agent did not respond. Review the schedule before creating it.")
        }
        hasGeneratedDraft = true
        isDescribing = false
    }

    /// Picks the project each run's agent works in, or none.
    private var projectPicker: some View {
        Picker("Project", selection: $draft.projectId) {
            Text("None").tag(UUID?.none)
            if !appState.projects.isEmpty {
                Divider()
            }
            ForEach(appState.projects) { project in
                Text(project.name).tag(UUID?.some(project.id))
            }
        }
        .accessibilityIdentifier("scheduled-task-project")
    }

    private var projectFooter: some View {
        Text(draft.projectId == nil
            ? "Optional. Without a project, the agent runs in Chat, outside any repository."
            : "The agent runs in this project's folder.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    /// Picks the model each run uses. "Default task agent" stores no model, so
    /// runs follow whatever Settings → Tasks resolves to at run time.
    private var modelMenu: some View {
        Menu {
            Button("Default task agent") {
                draft.agent.provider = nil
                draft.agent.model = nil
            }
            Divider()
            ForEach(appState.availableAgentModelSections(), id: \.id) { section in
                Section(section.title) {
                    ForEach(section.models, id: \.key) { model in
                        Button(model.displayName) {
                            draft.agent.provider = model.provider
                            draft.agent.model = model.id
                        }
                    }
                }
            }
        } label: {
            TaskBoardChipLabel(
                icon: "sparkles",
                title: modelMenuTitle,
                isActive: draft.agent.isAssigned
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("The model each run of this task uses")
    }

    private var modelMenuTitle: String {
        guard draft.agent.isAssigned else {
            return String(localized: "Default (\(appState.taskAgentLabel(appState.defaultTaskAgent())))")
        }
        return appState.taskAgentLabel(draft.agent)
    }

    @ViewBuilder
    private var parsedSchedulePreview: some View {
        switch parseResult {
        case .failure(let error):
            Label(error.localizedDescription, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(ClaudeTheme.statusError)
        case .success(let cron):
            let upcoming = Self.upcomingRuns(of: cron, count: 3)
            if upcoming.isEmpty {
                Label("This schedule never runs.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(ClaudeTheme.statusWarning)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Next runs")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(upcoming, id: \.self) { date in
                        Text(date.formatted(date: .complete, time: .shortened))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private static func upcomingRuns(of cron: CronExpression, count: Int) -> [Date] {
        var runs: [Date] = []
        var cursor = Date.now
        while runs.count < count, let next = cron.nextDate(after: cursor) {
            runs.append(next)
            cursor = next
        }
        return runs
    }

    private func save() {
        guard canSave else { return }
        var task = draft
        task.name = trimmedName
        task.prompt = trimmedPrompt
        task.cronExpression = draft.cronExpression.trimmingCharacters(in: .whitespacesAndNewlines)
        if let onConfirm {
            onConfirm(task)
        } else {
            appState.upsertScheduledTask(task)
            dismiss()
        }
    }

    private func cancel() {
        if let onConfirm {
            onConfirm(nil)
        } else {
            dismiss()
        }
    }
}

extension ScheduledTaskNotification {
    var title: LocalizedStringKey {
        switch self {
        case .none: "Don't notify"
        case .agentDecides: "Let the agent decide"
        case .completionReport: "Send the completion report"
        }
    }
}
