import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

/// A task with separate run history, connected chats and reviews, and configuration.
struct MobileTaskDetailView: View {
    @Environment(MobileCloudState.self) private var cloud
    enum Tab: Hashable {
        case runs
        case config
        case connections
    }

    @EnvironmentObject private var state: MobileAppState
    @Environment(\.dismiss) private var dismiss
    let projectID: UUID
    let taskID: UUID
    let onOpenChat: (String) -> Void

    @State private var editingTask: ProjectTask?
    @State private var followUpTask: ProjectTask?
    @State private var runtimeTask: ProjectTask?
    @State private var isWorking = false
    @State private var isLoadingConnections = false
    @State private var errorMessage: String?
    @State private var showingDeleteConfirm = false
    /// `nil` until the user picks one: Runs for a task that has a thread,
    /// Config otherwise.
    @State private var selectedTab: Tab?
    @State private var runRequest: MobileTaskRunRequest?

    private var board: TaskBoard { state.taskBoard(for: projectID) }
    private var task: ProjectTask? { board.tasks.first { $0.id == taskID } }

    private func tab(for task: ProjectTask) -> Tab {
        selectedTab ?? (state.usesCloudTasks ? (state.cloudTaskActivity(for: task) != nil ? .runs : .config) : (state.taskSessionID(task) != nil ? .runs : .config))
    }

    var body: some View {
        Group {
            if let task {
                switch tab(for: task) {
                case .runs:
                    MobileTaskRunsView(
                        task: task,
                        onFollowUp: { followUpTask = task },
                        onOpenChat: onOpenChat
                    )
                case .config:
                    content(task)
                case .connections:
                    connections(task)
                        .task(id: task.id) { await refreshConnections(task) }
                        .refreshable { await refreshConnections(task) }
                        .overlay {
                            if isLoadingConnections {
                                ProgressView()
                                    .padding()
                                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                            }
                        }
                }
            } else {
                ContentUnavailableView("Task Not Found", systemImage: "checklist", description: Text("It may have been deleted."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Task")
        .onAppear {
            if task != nil { AnalyticsService.shared.log(.projectTaskOpened) }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let task {
                ToolbarItem(placement: .principal) {
                    Picker("View", selection: Binding(
                        get: { tab(for: task) },
                        set: { MobileHaptics.buttonTap(); selectedTab = $0 }
                    )) {
                        Text("Runs").tag(Tab.runs)
                        Text("Connected Chats").tag(Tab.connections)
                        Text("Config").tag(Tab.config)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 340)
                    .accessibilityIdentifier("task-detail-tab")
                }
            }
        }
        .sheet(item: $editingTask) { task in
            NavigationStack {
                MobileTaskFormView(task: task, isNew: false)
                    .environmentObject(state)
            }
            .mobileSheetPresentation([.large])
        }
        .mobileRuntimeTaskChat($runtimeTask, session: state.runtimeSession)
        .sheet(item: $followUpTask) { task in
            NavigationStack {
                MobileTaskFollowUpView(task: task)
                    .environmentObject(state)
            }
            .mobileSheetPresentation([.medium, .large])
        }
        .mobileTaskRunDevicePicker($runRequest)
        .mobileTaskErrorAlert($errorMessage)
    }

    private func refreshConnections(_ task: ProjectTask) async {
        isLoadingConnections = true
        defer { isLoadingConnections = false }
        do { try await state.refreshTaskConnections(task) }
        catch where MobileCloudState.isCancellation(error) {}
        catch { errorMessage = error.localizedDescription }
    }

    @ViewBuilder
    private func connections(_ task: ProjectTask) -> some View {
        let links = state.taskLinkedSessions(task)
        if links.isEmpty, task.attentionReason == nil {
            ContentUnavailableView("No Connected Chats", systemImage: "bubble.left.and.bubble.right",
                description: Text(state.runtimeSession == nil
                    ? "Chats and review feedback appear here after this task runs on your Mac."
                    : "Run this task to see its connected chats."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                if let reason = task.attentionReason {
                    Section("Needs Attention") {
                        MarkdownContentView(text: reason)
                            .textSelection(.enabled)
                    }
                }
                ForEach(links) { link in
                    Section {
                        Button {
                            MobileHaptics.buttonTap()
                            if state.usesCloudTasks {
                                state.openThreadFromNotification(sessionID: link.id, projectID: nil)
                            }
                            onOpenChat(link.id)
                        } label: {
                            Label(link.title, systemImage: link.kind == .review ? "checkmark.bubble" : "bubble.left.and.text.bubble.right")
                        }
                        .disabled(state.usesCloudTasks && !state.isDesktopTaskSyncReady)
                        if let feedback = link.feedback, !feedback.isEmpty {
                            MarkdownContentView(text: feedback)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }

    private func content(_ task: ProjectTask) -> some View {
        let column = board.column(for: task.status)
        let isLocked = board.isStatusLocked(task)
        let sessionID = state.taskSessionID(task)
        return List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Text(task.title.isEmpty ? String(localized: "Untitled Task") : task.title)
                        .font(.title3.weight(.semibold))
                    MobileTaskPills(
                        board: board,
                        column: column,
                        story: board.story(id: task.storyId),
                        priority: task.priority,
                        version: task.version,
                        milestone: task.milestone,
                        tags: task.tags,
                        schedule: TaskSchedulePills(task: task, board: board)
                    )
                    if state.isTaskAgentRunning(task) {
                        Label("Agent is working on this task", systemImage: "bolt.fill")
                            .font(.footnote)
                            .foregroundStyle(.blue)
                    } else if state.isTaskClassifying(task) {
                        Label("Filling in details…", systemImage: "sparkles")
                            .font(.footnote)
                            .foregroundStyle(.purple)
                    }
                }
                .padding(.vertical, 4)
            }

            if let reason = task.attentionReason {
                Section("Needs Attention") {
                    MarkdownContentView(text: reason)
                        .foregroundStyle(.orange)
                        .font(.subheadline)
                }
            }

            Section("Description") {
                if task.details.isEmpty {
                    Text("No description")
                        .foregroundStyle(.secondary)
                } else {
                    MarkdownContentView(text: task.details)
                        .font(.subheadline)
                        .textSelection(.enabled)
                }
            }

            if !task.parentTaskIds.isEmpty {
                Section("Starts After") {
                    ForEach(task.parentTaskIds, id: \.self) { parentID in
                        if let parent = board.tasks.first(where: { $0.id == parentID }) {
                            Button(parent.title) { editingTask = parent }.disabled(!state.canModifyTaskBoard)
                        }
                    }
                }
            }

            let linkedChildren = board.tasks.filter { $0.parentTaskIds.contains(task.id) }
            if !linkedChildren.isEmpty {
                Section("Linked Tasks") {
                    ForEach(linkedChildren) { child in
                        Button(child.title) { editingTask = child }.disabled(!state.canModifyTaskBoard)
                    }
                }
            }

            if state.usesCloudTasks {
                if let id = task.assignedDeviceId {
                    Section("Assigned Mac") {
                        Text(cloud.devices.first { $0.id == id }?.name ?? "Previously assigned Mac")
                    }
                }
            } else if let runtime = state.runtimeSession {
                Section {
                    LabeledContent("Runtime", value: runtime.machine.name)
                    if let sessionID {
                        Button("Open Chat", systemImage: "bubble.left.and.text.bubble.right") {
                            MobileHaptics.buttonTap()
                            onOpenChat(sessionID)
                        }
                    }
                    if runtime.canStartThread {
                        Button("Run with Agent", systemImage: "play.fill") {
                            MobileHaptics.buttonTap()
                            runtimeTask = task
                        }
                        .disabled(state.isTaskAgentRunning(task))
                        .accessibilityIdentifier("runtime-task-run")
                    }
                } footer: {
                    if runtime.canStartThread {
                        Text("Review the prompt before sending. Running a task leaves it in the same column.")
                    }
                }
            } else {
                Section("Agent") {
                    LabeledContent("Model", value: state.taskAgentLabel(task.agent))
                    if task.agent.planMode {
                        LabeledContent("Plan mode", value: String(localized: "On"))
                    }
                    if let type = board.itemType(id: task.typeId) {
                        LabeledContent("Type", value: type.name)
                    }
                }
            }
            Section {
                if state.runtimeSession == nil, let sessionID {
                    Button {
                        onOpenChat(sessionID)
                    } label: {
                        Label("Open Chat", systemImage: "bubble.left.and.text.bubble.right")
                    }
                }
                if let chatColumn = board.firstChatColumn, state.moveStartsRun(task, to: chatColumn.id) {
                    Button {
                        runRequest = MobileTaskRunRequest(task: task, status: chatColumn.id)
                    } label: {
                        Label("Run with Agent", systemImage: "play.fill")
                    }
                }
                if state.runtimeSession == nil, sessionID != nil, !isLocked {
                    Button {
                        followUpTask = task
                    } label: {
                        Label("Send Follow-up", systemImage: "arrowshape.turn.up.right")
                    }
                }
                if state.runtimeSession == nil, let prompt = task.checkErrorFixPrompt, !isLocked,
                   sessionID != nil || (task.agent.isAssigned && board.firstChatColumn != nil) {
                    Button {
                        if sessionID != nil {
                            perform { try await state.sendTaskFollowUp(task, text: prompt) }
                        } else if let chatColumn = board.firstChatColumn {
                            runRequest = MobileTaskRunRequest(task: task, status: chatColumn.id)
                        }
                    } label: {
                        Label("Fix Check Error", systemImage: "wrench.and.screwdriver")
                    }
                }
                MobileActionMenu {
                    ForEach(board.effectiveColumns) { target in
                        Button {
                            if state.moveStartsRun(task, to: target.id) {
                                runRequest = MobileTaskRunRequest(task: task, status: target.id)
                            } else {
                                perform { try await state.moveTask(task, to: target.id) }
                            }
                        } label: {
                            Label(target.name, systemImage: target.systemImage)
                        }
                        .disabled(target.id == column.id)
                    }
                } label: {
                    Label("Move To", systemImage: "arrow.right.square")
                }
                .stableMenu(for: task, column.id, board.effectiveColumns)
                .disabled(isLocked)
            } footer: {
                if isLocked {
                    Text("The agent is working on this task; it moves on when the turn finishes.")
                }
            }
            .disabled(isWorking || !state.canEditCard(task))

            Section {
                LabeledContent("Created", value: task.createdAt.formatted(date: .abbreviated, time: .shortened))
                LabeledContent("Updated", value: task.updatedAt.formatted(date: .abbreviated, time: .shortened))
            }

            Section {
                Button("Delete Task", role: .destructive) {
                    showingDeleteConfirm = true
                }
                .disabled(!state.canEditCard(task))
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Edit") { editingTask = task }.disabled(!state.canEditCard(task))
            }
        }
        .overlay {
            if isWorking {
                ProgressView()
                    .padding()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .confirmationDialog("Delete Task?", isPresented: $showingDeleteConfirm, titleVisibility: .visible) {
            Button("Delete Task", role: .destructive) {
                perform {
                    try await state.deleteTask(task)
                    dismiss()
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func perform(_ operation: @escaping () async throws -> Void) {
        guard !isWorking else { return }
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                try await operation()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// A story: its description, progress, and child tasks.
struct MobileStoryDetailView: View {
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.dismiss) private var dismiss
    let projectID: UUID
    let storyID: UUID
    let onOpenChat: (String) -> Void

    @State private var editingStory: ProjectStory?
    @State private var editingTask: ProjectTask?
    @State private var showingQuickAdd = false
    @State private var showingDeleteConfirm = false
    @State private var errorMessage: String?

    private var board: TaskBoard { state.taskBoard(for: projectID) }
    private var story: ProjectStory? { board.story(id: storyID) }

    var body: some View {
        Group {
            if let story {
                content(story)
            } else {
                ContentUnavailableView("Story Not Found", systemImage: "rectangle.stack", description: Text("It may have been deleted."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Story")
        .onAppear {
            if story != nil { AnalyticsService.shared.log(.projectStoryOpened) }
        }
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editingStory) { story in
            NavigationStack {
                MobileStoryFormView(story: story, isNew: false)
                    .environmentObject(state)
            }
            .mobileSheetPresentation([.large])
        }
        .sheet(item: $editingTask) { task in
            NavigationStack {
                MobileTaskFormView(task: task, isNew: !board.tasks.contains { $0.id == task.id })
                    .environmentObject(state)
            }
            .mobileSheetPresentation([.large])
        }
        .sheet(isPresented: $showingQuickAdd) {
            NavigationStack {
                MobileQuickAddTaskView(projectID: projectID, storyID: storyID)
                    .environmentObject(state)
            }
            .mobileSheetPresentation([.medium, .large])
        }
        .mobileTaskErrorAlert($errorMessage)
    }

    private func content(_ story: ProjectStory) -> some View {
        let tasks = board.tasks(inStory: story.id).sorted {
            let lhs = board.columnIndex(of: board.resolvedStatus(of: $0))
            let rhs = board.columnIndex(of: board.resolvedStatus(of: $1))
            return lhs == rhs ? $0.sortIndex < $1.sortIndex : lhs < rhs
        }
        let progress = board.progress(for: story)
        return List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Text(story.title.isEmpty ? String(localized: "Untitled Story") : story.title)
                        .font(.title3.weight(.semibold))
                    if progress.total > 0 {
                        MobileStoryProgressBar(progress: progress)
                    }
                    MobileTaskPills(
                        board: board,
                        column: progress.total > 0 ? board.column(for: board.rolledUpStatus(for: story)) : nil,
                        priority: story.priority,
                        version: story.version,
                        milestone: story.milestone,
                        tags: story.tags,
                        schedule: TaskSchedulePills(story: story, progress: progress)
                    )
                }
                .padding(.vertical, 4)
                if !story.details.isEmpty {
                    MarkdownContentView(text: story.details)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }

            Section {
                if tasks.isEmpty {
                    Text("No tasks in this story yet.")
                        .foregroundStyle(.secondary)
                }
                ForEach(tasks) { task in
                    MobileTaskDetailButton(route: MobileTaskRoute.task(projectID: projectID, taskID: task.id), onOpenChat: onOpenChat) {
                        MobileTaskRow(task: task, board: board, showsColumn: true, showsStory: false)
                            .mobileCardMenuInset()
                    }
                    .modifier(MobileTaskActions(
                        task: task,
                        board: board,
                        onEdit: { editingTask = task },
                        onOpenChat: onOpenChat,
                        onError: { errorMessage = $0 }
                    ))
                }
            } header: {
                Text("Tasks")
            }

            Section {
                Button("Delete Story", role: .destructive) {
                    showingDeleteConfirm = true
                }
                .disabled(!state.canEditCard(story))
            } footer: {
                Text("Tasks in this story are kept and moved to the board root.")
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button {
                        editingTask = state.newTaskDraft(projectID: projectID, story: story)
                    } label: {
                        Label("New Task", systemImage: "square.and.pencil")
                    }
                    if state.runtimeSession == nil, !state.usesCloudTasks {
                        Button {
                            showingQuickAdd = true
                        } label: {
                            Label("Quick Add Task", systemImage: "sparkles")
                        }
                    }
                    Divider()
                    Button {
                        editingStory = story
                    } label: {
                        Label("Edit Story", systemImage: "pencil")
                    }
                    .disabled(!state.canEditCard(story))
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .stableMenu(for: projectID, story, state.usesCloudTasks, state.canEditCard(story))
                .disabled(!state.canModifyTaskBoard)
            }
        }
        .confirmationDialog("Delete Story?", isPresented: $showingDeleteConfirm, titleVisibility: .visible) {
            Button("Delete Story", role: .destructive) {
                Task {
                    do {
                        try await state.deleteStory(story)
                        dismiss()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}
