import RuntimeProtocol
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

/// Compact windows show a reorderable list. Wider windows preview boards side by side.
struct MobileTasksDashboardView: View {
    @Environment(MobileCloudState.self) private var cloud
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.isTaskSyncSuspended) private var isTaskSyncSuspended
    /// Opens a chat thread in the host.
    let onOpenChat: (String) -> Void

    @State private var searchText = ""
    @State private var showingNewProject = false
    @State private var showingProjectCards = false
    @State private var openingProject: UUID?
    @State private var feedback: String?
    @State private var recentlyHidden: Project?
    @AppStorage("mobile.tasks.hiddenProjects") private var savedHiddenProjects = Data()
    @State private var draft: ProjectTask?
    @State private var isLoading = false
    @State private var loadID = UUID()
    @State private var refreshRequest = 0
    @State private var refreshInterrupted = false
    @State private var errorMessage: String?
    @AppStorage("mobile.tasks.projectOrder") private var savedProjectOrder = Data()

    // Paired workspaces already have a project directory. Only materialize
    // boards whose cards actually enter the viewport.
    @State private var visibleBoardIDs: Set<UUID> = []
    @State private var refreshedBoardIDs: Set<UUID> = []

    private var lazyBoards: Bool { state.runtimeSession == nil && !state.usesCloudTasks }
    private var paused: Bool { isTaskSyncSuspended || (lazyBoards && state.activeSessionID != nil) }

    private var hasLoadedAny: Bool {
        !state.taskSnapshots.isEmpty
    }

    private var orderedProjects: [Project] {
        let keys = (try? JSONDecoder().decode([String].self, from: savedProjectOrder)) ?? []
        let ranks = Dictionary(keys.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        return state.taskProjects.enumerated().sorted { lhs, rhs in
            let left = ranks[orderKey(for: lhs.element)] ?? Int.max
            let right = ranks[orderKey(for: rhs.element)] ?? Int.max
            return left == right ? lhs.offset < rhs.offset : left < right
        }.map(\.element)
    }

    private var hiddenKeys: Set<String> {
        Set((try? JSONDecoder().decode([String].self, from: savedHiddenProjects)) ?? [])
    }

    private var visibleProjects: [Project] {
        orderedProjects.filter { !hiddenKeys.contains(visibilityKey(for: $0)) }
    }

    var body: some View {
        if let runtime = state.runtimeSession, runtime.status?.allows(.taskBoards) != true {
            ContentUnavailableView("Tasks Unavailable", systemImage: "checklist",
                description: Text(runtime.status?.supports(.taskBoards) == true
                    ? "This device needs project access to view tasks."
                    : "Update the runtime in Settings to manage project tasks."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle("Tasks")
                .navigationSubtitle(runtime.machine.name)
        } else if let runtime = state.runtimeSession {
            dashboard.navigationSubtitle(runtime.machine.name)
        } else {
            dashboard
        }
    }

    private var dashboard: some View {
        Group {
            if state.usesCloudTasks && !cloud.isSignedIn {
                ContentUnavailableView {
                    Label("Your Tasks", systemImage: "checklist")
                } description: {
                    Text("Sign in to manage your cloud projects while your Mac is offline.")
                } actions: {
                    Button("Sign In") { Task { await cloud.signIn() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(cloud.isSigningIn || cloud.isRestoring)
                    if cloud.isSigningIn || cloud.isRestoring { ProgressView() }
                    if let error = cloud.error { Text(error).foregroundStyle(.red) }
                }
            } else if sizeClass == .regular {
                overview
                    .navigationBarTitleDisplayMode(.inline)
            } else {
                list
                    .refreshable { await load() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Tasks")
        .onAppear {
            AnalyticsService.shared.log(.taskDashboardOpened)
        }
        .overlay {
            if !hasLoadedAny && isLoading {
                ProgressView("Loading tasks…")
            } else if refreshInterrupted && !isLoading && state.isTaskSyncReady && !paused {
                MobileTaskRefreshStatus(hasContent: !state.taskProjects.isEmpty) { refreshRequest += 1 }
                    .task(id: scenePhase) {
                        guard scenePhase == .active else { return }
                        do { try await Task.sleep(for: .seconds(30)) } catch { return }
                        refreshRequest += 1
                    }
            } else if state.taskProjects.isEmpty && (!state.usesCloudTasks || cloud.isSignedIn) {
                ContentUnavailableView(
                    "No Projects",
                    systemImage: "folder",
                    description: Text(state.runtimeSession != nil ? "Link a project in Projects to plan tasks here."
                        : state.usesCloudTasks ? "Create a project to plan its tasks here." : "Add a project on your Mac to plan its tasks here.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !orderedProjects.isEmpty && visibleProjects.isEmpty {
                ContentUnavailableView {
                    Label("All Project Cards Hidden", systemImage: "eye.slash")
                } description: {
                    Text("Restore cards from Project Cards.")
                } actions: {
                    Button("Project Cards") { openProjectCards() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .overlay(alignment: .topTrailing) {
            if let feedback {
                HStack {
                    Label(feedback, systemImage: "checkmark.circle.fill")
                    if let recentlyHidden {
                        Button("Undo") { setHidden(false, project: recentlyHidden) }
                    }
                }
                .font(.callout)
                .padding(12)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .padding(12)
                .accessibilityIdentifier("tasks-project-card-status")
            }
        }
        .task(id: feedback) {
            guard feedback != nil else { return }
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            feedback = nil
            recentlyHidden = nil
        }
        .navigationDestination(item: $openingProject) { id in
            MobileTaskBoardView(projectID: id, onOpenChat: onOpenChat, isModal: false)
                .toolbar { RemoteWorkspaceCloseToolbar(regularWidthOnly: true) }
        }
        .modifier(MobileTaskDestinations(onOpenChat: onOpenChat))
        .toolbar { projectToolbar }
        .sheet(item: $draft) { task in
            NavigationStack { MobileTaskFormView(task: task, isNew: true) }
                .mobileSheetPresentation([.large])
        }
        .sheet(isPresented: $showingNewProject) {
            FlowcyProjectForm { await load() }
                .mobileSheetPresentation()
        }
        .sheet(isPresented: $showingProjectCards) {
            MobileProjectCardsSheet(projects: orderedProjects,
                                    isHidden: { hiddenKeys.contains(visibilityKey(for: $0)) },
                                    setHidden: { hidden, project in setHidden(hidden, project: project) },
                                    reorder: saveOrder)
                .mobileSheetPresentation()
        }
        .onReceive(NotificationCenter.default.publisher(for: .flowcyDashboardChanged)) { _ in
            refreshRequest += 1
        }
        .task(id: "\(state.taskSyncReloadKey)|\(cloud.isSignedIn)|\(paused)|\(scenePhase)|\(refreshRequest)") {
            guard !paused, scenePhase == .active else { return }
            await state.restoreCloudTaskCacheIfNeeded()
            guard state.isTaskSyncReady else { return }
            await load()
        }
        .task(id: visibleBoardIDs) {
            guard lazyBoards, !paused, scenePhase == .active, state.isTaskSyncReady else { return }
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            await loadVisibleBoards()
        }
        .mobileTaskErrorAlert($errorMessage)
    }

    @ToolbarContentBuilder
    private var projectToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button("Project Cards", systemImage: "rectangle.stack") { openProjectCards() }
                .accessibilityIdentifier("tasks-project-cards")
        }
        if state.usesCloudTasks && cloud.isSignedIn {
            ToolbarItem(placement: .primaryAction) {
                Button("New Project", systemImage: "folder.badge.plus") {
                    MobileHaptics.buttonTap()
                    showingNewProject = true
                }
            }
        }
    }

    // MARK: - iPad overview

    private var overview: some View {
        GeometryReader { proxy in
            let projects = visibleProjects
            let available = max(0, proxy.size.width - 32)
            // Share the width when all projects fit. Otherwise reveal the next board.
            let slots = max(1, Int((available + 16) / 336))
            let columns = CGFloat(max(1, min(slots, projects.count)))
            let peek: CGFloat = projects.count > slots ? 44 : 0
            let width = max(0, (available - peek + 16) / columns - 16)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(projects) { project in
                        MobileProjectTaskCard(project: project, keyword: searchText, onOpen: { openBoard(project) },
                                              onHide: { setHidden(true, project: project) },
                                              onCreate: { createTask(in: project) }, onOpenChat: onOpenChat)
                            .frame(width: width, height: max(proxy.size.height - 32, 0), alignment: .top)
                            .onScrollVisibilityChange { visible in setVisible(project.id, visible) }
                            .mobileLegacyDrop { items, _ in
                                guard let dragged = items.first,
                                      dragged.hasPrefix("task-project:"),
                                      let moved = UUID(uuidString: String(dragged.dropFirst("task-project:".count)))
                                else { return false }
                                return reorder(moving: moved, onto: project.id)
                            }
                            .mobileReorderItem()
                    }
                    .mobileReorderable()
                }
                .mobileReorderContainer(for: Project.self, move: reorderProjects)
                .scrollTargetLayout()
                .padding(16)
                .animation(.snappy(duration: 0.3), value: orderedProjects.map(\.id))
            }
            .scrollTargetBehavior(.viewAligned)
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize, axes: .vertical)
        }
        .background(Color(.systemGroupedBackground))
        .searchable(text: $searchText, prompt: Text("Filter stories and tasks"))
        .accessibilityIdentifier("tasks-ipad-overview")
    }

    // MARK: - iPhone list

    private var list: some View {
        List {
            Section {
                ForEach(visibleProjects) { project in
                    HStack(alignment: .top, spacing: 8) {
                        MobileProjectTaskSummaryRow(project: project, snapshot: state.taskSnapshots[project.id])
                            .contentShape(Rectangle())
                            .onTapGesture { openBoard(project) }
                            .accessibilityElement(children: .combine)
                            .accessibilityAddTraits(.isButton)
                            .accessibilityIdentifier("tasks-dashboard-project-\(project.id.uuidString)")
                        MobileProjectCardMenu(projectID: project.id, onOpen: { openBoard(project) },
                                              onHide: { setHidden(true, project: project) },
                                              onCreate: { createTask(in: project) })
                    }
                    .padding(.vertical, 6)
                    .onAppear { setVisible(project.id, true) }
                    .onDisappear { setVisible(project.id, false) }
                    .mobileReorderItem()
                }
                // Let List commit its native row moves directly to the saved order.
                .onMove { source, destination in
                    var visible = visibleProjects
                    visible.move(fromOffsets: source, toOffset: destination)
                    var iterator = visible.makeIterator()
                    // Keep hidden cards in their saved slots while moving visible rows.
                    saveOrder(orderedProjects.map { project in
                        hiddenKeys.contains(visibilityKey(for: project)) ? project : (iterator.next() ?? project)
                    })
                }
            } header: {
                if !visibleProjects.isEmpty {
                    Text("Project boards")
                        .font(.headline)
                        .textCase(nil)
                        .foregroundStyle(.primary)
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private func openBoard(_ project: Project) {
        MobileHaptics.buttonTap()
        openingProject = project.id
    }

    private func createTask(in project: Project) {
        MobileHaptics.buttonTap()
        draft = state.newTaskDraft(projectID: project.id, story: nil)
    }

    private func reorderProjects(_ sources: [UUID], before target: UUID?) {
        guard let visible = mobileReordered(visibleProjects, moving: sources, before: target) else { return }
        var iterator = visible.makeIterator()
        saveOrder(orderedProjects.map { project in
            hiddenKeys.contains(visibilityKey(for: project)) ? project : (iterator.next() ?? project)
        })
    }

    private func orderKey(for project: Project) -> String {
        if let runtime = state.runtimeSession { return "runtime:\(runtime.machine.id):\(project.id.uuidString)" }
        if let cloudId = project.cloudId { return "cloud:\(cloudId)" }
        return "local:\(project.id.uuidString)"
    }

    private func visibilityKey(for project: Project) -> String {
        if state.runtimeSession != nil { return orderKey(for: project) }
        if let cloudID = project.cloudId { return "cloud:\(cloud.accountID ?? "signed-in"):\(cloudID)" }
        return "local:\(project.id.uuidString)"
    }

    private func openProjectCards() {
        MobileHaptics.buttonTap()
        showingProjectCards = true
    }

    private func setHidden(_ hidden: Bool, project: Project) {
        var keys = hiddenKeys
        if hidden { keys.insert(visibilityKey(for: project)) }
        else { keys.remove(visibilityKey(for: project)) }
        withAnimation(.snappy) {
            savedHiddenProjects = (try? JSONEncoder().encode(keys.sorted())) ?? Data()
        }
        MobileHaptics.buttonTap()
        recentlyHidden = hidden ? project : nil
        feedback = hidden ? "\(project.name) hidden" : "\(project.name) restored"
    }

    private func saveOrder(_ projects: [Project]) {
        MobileHaptics.buttonTap()
        recentlyHidden = nil
        feedback = "Project cards reordered"
        // Keep other machines' card arrangements when this workspace is reordered.
        let previous = (try? JSONDecoder().decode([String].self, from: savedProjectOrder)) ?? []
        let scope = state.runtimeSession.map { "runtime:\($0.machine.id):" }
        let retained = previous.filter { key in
            if let scope { return !key.hasPrefix(scope) }
            return key.hasPrefix("runtime:")
        }
        withAnimation(.snappy(duration: 0.3)) {
            savedProjectOrder = (try? JSONEncoder().encode(retained + projects.map(orderKey))) ?? Data()
        }
    }

    private func reorder(moving moved: UUID, onto target: UUID) -> Bool {
        guard let projects = orderedProjects.reordered(moving: moved, onto: target) else { return false }
        saveOrder(projects)
        return true
    }

    private func setVisible(_ id: UUID, _ visible: Bool) {
        if visible { visibleBoardIDs.insert(id) }
        else { visibleBoardIDs.remove(id) }
    }

    private func loadVisibleBoards() async {
        guard !paused, scenePhase == .active, state.isTaskSyncReady, !Task.isCancelled else { return }
        let ids = visibleBoardIDs.intersection(visibleProjects.map(\.id))
            .subtracting(refreshedBoardIDs).subtracting(state.loadingTaskBoardProjects)
        guard !ids.isEmpty else { return }
        refreshedBoardIDs.formUnion(ids)
        let result = await state.loadTaskBoards(projectIDs: Array(ids))
        guard !Task.isCancelled else {
            refreshedBoardIDs.subtract(ids)
            return
        }
        if let failure = result {
            refreshedBoardIDs.subtract(ids)
            refreshInterrupted = failure == .connectionInterrupted
            if case .failed(let message) = failure { errorMessage = message }
        }
    }

    private func load() async {
        if lazyBoards {
            refreshedBoardIDs.removeAll()
            refreshInterrupted = false
            await loadVisibleBoards()
            return
        }
        let current = UUID()
        loadID = current
        isLoading = true
        defer { if loadID == current { isLoading = false } }
        let failure = await state.loadAllTaskBoards()
        guard loadID == current, !Task.isCancelled else { return }
        refreshInterrupted = failure == .connectionInterrupted
        if case .failed(let message) = failure { errorMessage = message }
    }
}

/// A project's name with its board summarized as per-column counts and
/// overall progress.
struct MobileProjectTaskSummaryRow: View {
    @EnvironmentObject private var state: MobileAppState
    let project: Project
    let snapshot: MobileTaskBoardSnapshot?

    var body: some View {
        let tasks = snapshot.map { $0.board.tasks(matching: $0.board.defaultView) } ?? []
        let summary = snapshot.map { progress($0.board, tasks: tasks) }
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                MobileProjectBadge(title: project.name, id: project.cloudId ?? project.id.uuidString)
                VStack(alignment: .leading, spacing: 3) {
                    Text(project.name)
                        .font(.headline)
                        .lineLimit(2)
                    subtitle(summary)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if isRunning {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Agent running")
                }
            }
            if let board = snapshot?.board, let summary {
                let view = board.defaultView
                let storyCount = board.stories(matching: view).count
                if !tasks.isEmpty {
                    MobileStoryProgressBar(progress: summary)
                }
                if !tasks.isEmpty || storyCount > 0 || board.effectiveViews.count > 1 {
                    FlowLayout(spacing: 5) {
                        if board.effectiveViews.count > 1 {
                            TaskPill(text: view.name, icon: view.layout.systemImage)
                        }
                        ForEach(board.effectiveColumns) { column in
                            let count = tasks.filter { board.resolvedStatus(of: $0) == column.id }.count
                            if count > 0 {
                                TaskPill(text: "\(column.name) \(count)", icon: column.systemImage, tint: column.tint)
                            }
                        }
                        if storyCount > 0 {
                            TaskPill(text: storyCount == 1 ? String(localized: "1 story") : String(localized: "\(storyCount) stories"),
                                     icon: "rectangle.stack")
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func subtitle(_ summary: StoryProgress?) -> some View {
        if let summary {
            let open = summary.total - summary.done
            if summary.total == 0 {
                Text("No tasks yet")
            } else if open == 0 {
                Text("All tasks done")
            } else if open == 1 {
                Text("1 open task")
            } else {
                Text("\(open) open tasks")
            }
        } else if state.loadingTaskBoardProjects.contains(project.id) || !state.isTaskSyncReady {
            Text("Loading tasks…")
        } else {
            Label("Tasks unavailable", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        }
    }

    private var isRunning: Bool {
        snapshot?.board.tasks.contains { state.isTaskAgentRunning($0) } ?? false
    }

    /// Progress of the default view's tasks, using the same done / started
    /// split as a story.
    private func progress(_ board: TaskBoard, tasks: [ProjectTask]) -> StoryProgress {
        let columns = board.effectiveColumns
        let chatStart = columns.firstIndex(where: \.triggersChat)
        var done = 0
        var active = 0
        for task in tasks {
            let index = board.columnIndex(of: board.resolvedStatus(of: task))
            if columns[index].countsAsDone {
                done += 1
            } else if let chatStart, index >= chatStart {
                active += 1
            }
        }
        return StoryProgress(done: done, active: active, total: tasks.count)
    }
}

private struct MobileProjectCardMenu: View {
    @EnvironmentObject private var state: MobileAppState
    let projectID: UUID
    let onOpen: () -> Void
    let onHide: () -> Void
    let onCreate: () -> Void

    var body: some View {
        MobileCardMenu(label: "Project Card Actions", identifier: "tasks-project-actions-\(projectID.uuidString)") {
            Button("Open Project Board", systemImage: "rectangle.split.3x1", action: onOpen)
            Button("New Task", systemImage: "plus", action: onCreate)
                .disabled(state.taskSnapshots[projectID] == nil || !state.isTaskSyncReady || !state.canModifyTaskBoard)
            Divider()
            Button("Hide Project Card", systemImage: "eye.slash", action: onHide)
        }
        .stableMenu(for: projectID, state.taskSnapshots[projectID] != nil, state.isTaskSyncReady && state.canModifyTaskBoard)
    }
}

struct MobileProjectTaskCard: View {
    @EnvironmentObject private var state: MobileAppState
    let project: Project
    var keyword = ""
    let onOpen: () -> Void
    let onHide: () -> Void
    let onCreate: () -> Void
    let onOpenChat: (String) -> Void

    /// How many stories the card lists, matching the Mac overview.
    private static let previewLimit = 10

    private var snapshot: MobileTaskBoardSnapshot? { state.taskSnapshots[project.id] }
    private var board: TaskBoard { state.taskBoard(for: project.id) }

    private var stories: [ProjectStory] {
        board.stories(matching: board.defaultView)
            .filter { $0.matches(keyword: keyword) }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Tasks outside any story, shown when the project has no stories yet.
    private var looseTasks: [ProjectTask] {
        board.tasks(matching: board.defaultView)
            .filter { $0.storyId == nil && $0.matches(keyword: keyword) }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                MobileProjectTaskSummaryRow(project: project, snapshot: snapshot)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onOpen)
                    .mobileLegacyDrag("task-project:\(project.id.uuidString)")
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint("Opens the project board. Long press and drag to reorder.")
                    .accessibilityIdentifier("tasks-dashboard-project-\(project.id.uuidString)")
                MobileProjectCardMenu(projectID: project.id, onOpen: onOpen, onHide: onHide, onCreate: onCreate)
            }
            .padding(14)

            Divider()

            let recentStories = stories
            let recentTasks = recentStories.isEmpty ? looseTasks : []
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if !recentStories.isEmpty {
                        let rollups = board.storyRollups()
                        ForEach(recentStories.prefix(Self.previewLimit)) { story in
                            MobileTaskDetailButton(route: MobileTaskRoute.story(projectID: project.id, storyID: story.id), onOpenChat: onOpenChat) {
                                cardRow { MobileStoryRow(story: story, board: board, rollup: rollups[story.id]) }
                            }
                            .buttonStyle(.plain)
                        }
                    } else {
                        ForEach(recentTasks.prefix(Self.previewLimit)) { task in
                            MobileTaskDetailButton(route: MobileTaskRoute.task(projectID: project.id, taskID: task.id), onOpenChat: onOpenChat) {
                                cardRow { MobileTaskRow(task: task, board: board, showsColumn: true) }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if snapshot != nil && recentStories.isEmpty && recentTasks.isEmpty {
                    if !keyword.isEmpty {
                        ContentUnavailableView.search(text: keyword)
                    } else if board.tasks.isEmpty && board.stories.isEmpty {
                        ContentUnavailableView {
                            Label("Add your first task", systemImage: "checklist")
                        } actions: {
                            Button("New Task", systemImage: "plus", action: onCreate)
                                .buttonStyle(.borderedProminent)
                                .disabled(!state.isTaskSyncReady || !state.canModifyTaskBoard)
                        }
                    } else {
                        ContentUnavailableView {
                            Label("Nothing in this view", systemImage: "line.3.horizontal.decrease")
                        } actions: {
                            Button("Open Board", action: onOpen)
                        }
                    }
                }
            }
            .accessibilityIdentifier("tasks-ipad-project-content-\(project.id.uuidString)")
        }
        .mobileCardSurface()
    }

    private func cardRow<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
    }
}
