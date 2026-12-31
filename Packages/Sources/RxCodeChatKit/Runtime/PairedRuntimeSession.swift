import Observation
import RuntimeProtocol
import RxCodeCore
import SwiftUI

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

/// Display-only deletions shared by personal and project chats on one host.
@MainActor
public struct RuntimePromptDeletions {
    let directory: RuntimeDirectory
    let machineID: String

    public var ids: Set<UUID> { directory.deletedPrompts[machineID] ?? [] }

    public func delete(_ id: UUID) throws {
        try directory.deletePrompt(id, on: machineID)
    }
}

/// Data for one open workspace. The selected Mac and its sync connection stay untouched.
@MainActor @Observable
public final class PairedRuntimeSession {
    private let initialMachine: RemoteAgents.Machine
    let directory: RuntimeDirectory
    private let transport: @MainActor (RuntimeCommand) async throws -> RuntimeReply
    public private(set) var folders: [RuntimeWorkspace] = []
    private var snapshot = RuntimeHistory()
    public var runs: [RuntimeRun] { snapshot.runs }
    public var conversationSummaries: [RuntimeConversation] { snapshot.summaries }
    public var agents: [RuntimeAgent] { directory.agents[initialMachine.id] ?? [] }
    public private(set) var hasLoaded = false
    public private(set) var error: String?
    public private(set) var revision = 0
    @ObservationIgnored private var refreshID = 0

    public convenience init(_ machine: RemoteAgents.Machine) {
        self.init(machine: machine, directory: .shared) { command in
            try await RemoteAgents.request(command, on: machine.id)
        }
    }

    init(machine: RemoteAgents.Machine, directory: RuntimeDirectory,
         request: @escaping @MainActor (RuntimeCommand) async throws -> RuntimeReply) {
        initialMachine = machine
        self.directory = directory
        transport = request
    }

    var host: ExecutionMachine? { directory.machines.first { $0.id == initialMachine.id } }
    public var isPaired: Bool { host != nil }
    public var isOnline: Bool { directory.routes[initialMachine.id] != nil }
    public var status: RuntimeStatus? { directory.statuses[initialMachine.id] }
    public var machine: RemoteAgents.Machine {
        .init(id: initialMachine.id, name: host?.name ?? initialMachine.name, isConnected: isOnline)
    }
    public var canStartThread: Bool { isOnline && status?.canRunProjects == true }
    public var conversations: [RuntimeRun] { conversationSummaries.map(\.latest) }
    public var promptDeletions: RuntimePromptDeletions { .init(directory: directory, machineID: initialMachine.id) }

    public func isUnread(_ thread: RuntimeConversation) -> Bool {
        directory.isUnread(thread, on: machine.id)
    }

    public func history(for reference: UUID, updating timeline: [RuntimeRun] = [], markRead: Bool = true) async throws -> [RuntimeRun] {
        guard let status, status.allows(.conversations) else { throw RuntimeFailure("Conversation unavailable") }
        let result = try await RuntimeHistory.history(for: reference, updating: timeline,
            paged: status.allows(.conversationHistory), request: request)
        try Task.checkCancellation()
        guard self.status?.allows(.conversations) == true else { throw RuntimeFailure("Conversation unavailable") }
        if markRead, let last = result.last {
            directory.markRead(last, on: machine.id)
        }
        return result
    }

    public var modelSections: [AgentModelSection] {
        guard let host, let status, status.canRunProjects else { return [] }
        return RemoteAgents.sections(on: host, status: status)
    }

    public func loadModels() async {
        guard let host else { return }
        try? await RemoteAgents.loadModels(on: host, directory: directory)
    }

    public func request(_ command: RuntimeCommand) async throws -> RuntimeReply {
        let reply = try await transport(command)
        if case .submit = command, let turn = reply.runs?.first {
            // A list already in flight may predate the submission.
            refreshID += 1
            snapshot.accepted(turn)
            revision += 1
        }
        return reply
    }

    public func refresh(includeAgents: Bool = true) async {
        refreshID += 1
        let id = refreshID
        do {
            guard let remote = try await request(.status).status else {
                throw RuntimeFailure(String(localized: "Missing runtime status", bundle: .module))
            }
            guard id == refreshID else { return }
            if !remote.allows(.projects) { folders = [] }
            if !remote.allows(.conversations) { snapshot = RuntimeHistory() }
            let projects = remote.allows(.projects) ? try await request(.workspaces).workspaces ?? [] : []
            let history = remote.allows(.conversations)
                ? try await snapshot.refreshed(paged: remote.allows(.conversationHistory), request: request)
                : RuntimeHistory()
            guard id == refreshID, !Task.isCancelled else { return }
            folders = projects.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            snapshot = history
            hasLoaded = true
            error = nil
            revision += 1
            if includeAgents && remote.allows(.agents) { _ = try? await request(.agents) }
        } catch {
            guard id == refreshID, !Task.isCancelled else { return }
            if status == nil {
                folders = []
                snapshot = RuntimeHistory()
                hasLoaded = false
            }
            self.error = error.localizedDescription
            revision += 1
        }
    }

    /// Keep the submission ID across transport retries to avoid starting a second job.
    public func startThread(id: UUID, workspaceID: UUID, modelID: String?, prompt: String) async throws -> UUID {
        guard canStartThread, folders.contains(where: { $0.id == workspaceID }),
              let choice = RemoteAgentSelection(modelID), choice.machineID == machine.id,
              status?.installed.contains(choice.client) == true else {
            throw RuntimeFailure(String(localized: "Choose an available project and coding client on this runtime.", bundle: .module))
        }
        let message = RuntimeSubmission(id: id, workspace: workspaceID, provider: choice.client,
                                        model: choice.model, prompt: prompt)
        guard let run = try await request(.submit(message)).runs?.first, run.submission == message else {
            throw RuntimeFailure(String(localized: "Missing thread acknowledgement.", bundle: .module))
        }
        return run.conversationID ?? run.id
    }
}

extension PairedRuntimeSession {
    @ViewBuilder public func addProject() -> some View {
        if let host, status?.allows(.modifyProjects) == true {
            RuntimeLink(machine: host, project: nil, request: { command, _ in try await self.request(command) })
        }
    }

    @ViewBuilder public func files(in workspaceID: UUID) -> some View {
        if let host, let workspace = folders.first(where: { $0.id == workspaceID }) {
            RuntimeFiles(machine: host, workspace: workspace)
        }
    }
}

/// Reuse the desktop runtime chat, including approvals, follow-ups and file access.
public struct PairedRuntimeChat: View {
    let session: PairedRuntimeSession
    let workspaceID: UUID?
    let runID: UUID?
    let task: ProjectTask?
    let loading: Bool
    let onClose: (() -> Void)?

    public init(session: PairedRuntimeSession, workspaceID: UUID? = nil, runID: UUID? = nil,
                task: ProjectTask? = nil, loading: Bool = false, onClose: (() -> Void)? = nil) {
        self.session = session
        self.workspaceID = workspaceID
        self.runID = runID
        self.task = task
        self.loading = loading
        self.onClose = onClose
    }

    public var body: some View {
        let initial = runID.flatMap { id in session.conversationSummaries.first { $0.contains(id) }?.latest }
        let project = workspaceID ?? initial?.submission.workspace
        if !loading, let host = session.host, let folder = session.folders.first(where: { $0.id == project }),
           session.status?.allows(.conversations) == true, runID == nil || initial?.submission.workspace == project {
            let agents = session.directory.agents[host.id] ?? []
            RuntimeChat(machine: host, agent: agents.first { $0.id == initial?.submission.agent },
                        workspace: folder, initial: initial, task: task, availableAgents: agents,
                        request: { command, _ in try await session.request(command) }, directory: session.directory,
                        projectPresentation: .init(close: onClose))
                .id("\(host.id)/\(runID?.uuidString ?? folder.id.uuidString)")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
        } else {
            Group {
                if loading {
                    ProgressView().controlSize(.small)
                } else {
                    ContentUnavailableView("Thread Unavailable", systemImage: "bubble.left.and.exclamationmark.bubble.right",
                        description: Text("Check your project and conversation access on \(session.machine.name)."))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topTrailing) {
                if let onClose { RuntimeProjectCloseButton(close: onClose).padding(16) }
            }
        }
    }
}
