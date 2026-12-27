import Observation
import RuntimeProtocol
import RxCodeCore
import SwiftUI

/// Data for one open workspace. The selected Mac and its sync connection stay untouched.
@MainActor @Observable
public final class PairedRuntimeSession {
    private let initialMachine: RemoteAgents.Machine
    let directory: RuntimeDirectory
    private let transport: @MainActor (RuntimeCommand) async throws -> RuntimeReply
    public private(set) var folders: [RuntimeWorkspace] = []
    public private(set) var runs: [RuntimeRun] = []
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
    public var conversations: [RuntimeRun] { runs.conversationHeads }

    public var modelSections: [AgentModelSection] {
        guard let host, let status, status.canRunProjects else { return [] }
        return RemoteAgents.sections(on: host, status: status,
            codex: BuiltInModelIDs.fallbackCodexModels.map { .init(provider: .codex, id: $0, displayName: $0) },
            claude: BuiltInModelIDs.availableModels.map { .init(provider: .claudeCode, id: $0, displayName: $0) })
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
            runs.removeAll { $0.id == turn.id }
            runs.append(turn)
            revision += 1
        }
        return reply
    }

    public func refresh() async {
        refreshID += 1
        let id = refreshID
        do {
            guard let remote = try await request(.status).status else {
                throw RuntimeFailure(String(localized: "Missing runtime status", bundle: .module))
            }
            guard id == refreshID else { return }
            if !remote.allows(.projects) { folders = [] }
            if !remote.allows(.conversations) { runs = [] }
            let projects = remote.allows(.projects) ? try await request(.workspaces).workspaces ?? [] : []
            let history = remote.allows(.conversations) ? try await request(.runs).runs ?? [] : []
            guard id == refreshID, !Task.isCancelled else { return }
            folders = projects.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            runs = history
            hasLoaded = true
            error = nil
            revision += 1
            if remote.allows(.agents) { _ = try? await request(.agents) }
        } catch {
            guard id == refreshID, !Task.isCancelled else { return }
            if status == nil {
                folders = []
                runs = []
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
        return run.id
    }
}

extension Array where Element == RuntimeRun {
    /// Each follow-up is a new run. Only the latest turn opens a resumable conversation.
    var conversationHeads: [RuntimeRun] {
        let parents = Set(compactMap { $0.submission.parent })
        return filter { !parents.contains($0.id) }.sorted { $0.created > $1.created }
    }
}

#if os(iOS)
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

    public init(session: PairedRuntimeSession, workspaceID: UUID? = nil, runID: UUID? = nil, task: ProjectTask? = nil) {
        self.session = session
        self.workspaceID = workspaceID
        self.runID = runID
        self.task = task
    }

    public var body: some View {
        let initial = session.runs.first { $0.id == runID }
        let project = workspaceID ?? initial?.submission.workspace
        if let host = session.host, let folder = session.folders.first(where: { $0.id == project }),
           session.status?.allows(.conversations) == true, runID == nil || initial != nil {
            let agents = session.directory.agents[host.id] ?? []
            RuntimeChat(machine: host, agent: agents.first { $0.id == initial?.submission.agent },
                        workspace: folder, initial: initial, task: task, availableAgents: agents,
                        request: { command, _ in try await session.request(command) }, directory: session.directory)
                .navigationBarTitleDisplayMode(.inline)
        } else {
            ContentUnavailableView("Thread Unavailable", systemImage: "bubble.left.and.exclamationmark.bubble.right",
                description: Text("Check your project and conversation access on \(session.machine.name)."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
#endif
