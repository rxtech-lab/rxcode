import Foundation
import Observation
import RuntimeProtocol
import RxCodeChatKit
import RxCodeCore

/// One directory per process. A second workspace window observes the same host
/// session and cannot start a competing refresh of its conversation cursor.
@MainActor @Observable
final class DesktopRuntimeHistory {
    private(set) var sessions: [PairedRuntimeSession] = []
    @ObservationIgnored private var refreshing: Set<String> = []
    @ObservationIgnored private var lastCheck: [String: ContinuousClock.Instant] = [:]

    func reconcile(_ machines: [RemoteAgents.Machine], makeSession: (RemoteAgents.Machine) -> PairedRuntimeSession) {
        let paired = Set(machines.map(\.id))
        sessions.removeAll { !paired.contains($0.machine.id) }
        lastCheck = lastCheck.filter { paired.contains($0.key) }
        for machine in machines where !sessions.contains(where: { $0.machine.id == machine.id }) {
            sessions.append(makeSession(machine))
        }
    }

    func observe(_ machines: [RemoteAgents.Machine]) async {
        guard !Task.isCancelled else { return }
        reconcile(machines) { PairedRuntimeSession($0) }
        guard !machines.isEmpty else { return }

        while !Task.isCancelled {
            await withTaskGroup(of: Void.self) { group in
                for session in sessions {
                    let id = session.machine.id
                    if let previous = lastCheck[id], previous.duration(to: .now) < .seconds(10) { continue }
                    guard refreshing.insert(id).inserted else { continue }
                    group.addTask { @MainActor [self] in
                        defer { refreshing.remove(id) }
                        await session.refresh(includeAgents: false)
                        if !Task.isCancelled { lastCheck[id] = .now }
                    }
                }
            }
            try? await Task.sleep(for: .seconds(12))
        }
    }

    func projects(matching projects: [Project], origins: [String: String] = [:]) -> [DesktopRuntimeProject] {
        guard !sessions.isEmpty else { return [] }
        let index = RuntimeProjectIndex(projects, origins: origins)
        return sessions.flatMap { DesktopRuntimeProject.projects(on: $0, matching: index) }
    }
}

/// A workspace linked explicitly by RuntimeLink keeps its UUID. Independently
/// added checkouts need one unambiguous match, never a folder name or path.
struct RuntimeProjectIndex {
    private struct Entry {
        let id: UUID
        let repository: String?
        let flowcy: String?
    }
    private let entries: [Entry]

    /// Local projects only persist GitHub slugs. Resolve other Git hosts off the main actor.
    nonisolated static func origins(at paths: [String]) async -> [String: String] {
        await withTaskGroup(of: (String, String)?.self) { group in
            for path in paths {
                group.addTask {
                    guard !Task.isCancelled, FileManager.default.fileExists(atPath: path + "/.git"),
                          let origin = await GitHelper.run(["config", "--local", "--get", "remote.origin.url"],
                                                           at: path, timeout: 5),
                          let id = RuntimeWorkspace.repositoryID(for: origin) else { return nil }
                    return (path, id)
                }
            }
            var result: [String: String] = [:]
            for await entry in group {
                if let (path, id) = entry { result[path] = id }
            }
            return result
        }
    }

    init(_ projects: [Project], origins: [String: String] = [:]) {
        entries = projects.map { project in
            let repository = project.gitHubRepo.flatMap { slug -> String? in
                let value = slug.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty else { return nil }
                return RuntimeWorkspace.repositoryID(for: value.contains(":") ? value : "https://github.com/\(value)")
            }
            return Entry(id: project.id, repository: repository ?? origins[project.path], flowcy: project.cloudId)
        }
    }

    func projectID(for workspace: RuntimeWorkspace) -> UUID {
        if entries.contains(where: { $0.id == workspace.id }) { return workspace.id }
        let repository = workspace.repositoryID
        if let flowcy = workspace.flowcyProjectID, !flowcy.isEmpty {
            let linked = entries.filter { $0.flowcy == flowcy }
            if !linked.isEmpty {
                let compatible = linked.filter { repository == nil || $0.repository == nil || $0.repository == repository }
                return compatible.count == 1 ? compatible[0].id : workspace.id
            }
        }
        guard let repository, !repository.isEmpty else { return workspace.id }
        let matches = entries.filter {
            $0.repository == repository && ($0.flowcy == nil || workspace.flowcyProjectID == nil)
        }
        return matches.count == 1 ? matches[0].id : workspace.id
    }
}

struct DesktopRuntimeProject: Identifiable {
    let session: PairedRuntimeSession
    let workspace: RuntimeWorkspace
    /// Used only for sidebar grouping. Runtime requests always use the host's workspace.
    let projectID: UUID
    let threads: [DesktopRuntimeThread]

    var id: String { "\(session.machine.id)/\(workspace.id)" }

    static func projects(on session: PairedRuntimeSession, matching index: RuntimeProjectIndex = .init([])) -> [Self] {
        guard session.isPaired, let status = session.status,
              status.allows(.projects), status.allows(.conversations) else { return [] }
        var grouped: [UUID: [RuntimeConversation]] = [:]
        for chat in session.conversationSummaries {
            let run = chat.latest
            guard let workspace = run.submission.workspace, run.submission.delegatedBy == nil,
                  run.automationID == nil else { continue }
            grouped[workspace, default: []].append(chat)
        }
        return session.folders.map { workspace in
            let projectID = index.projectID(for: workspace)
            let threads = grouped[workspace.id, default: []].map {
                DesktopRuntimeThread(session: session, workspaceID: workspace.id, projectID: projectID, conversation: $0)
            }
            return .init(session: session, workspace: workspace, projectID: projectID, threads: threads)
        }
    }
}

struct DesktopRuntimeThread: Identifiable {
    let session: PairedRuntimeSession
    let workspaceID: UUID
    let projectID: UUID
    let conversation: RuntimeConversation
    var id: String { "runtime/\(session.machine.id)/\(conversation.id)" }

    var status: ChatStatus {
        switch conversation.latest.phase {
        case .running, .accepted: .streaming
        case .waiting: .awaitingPermission
        case .failed: .error(conversation.latest.failure ?? String(localized: "Run failed"))
        case .completed, .interrupted: session.isUnread(conversation) ? .done : .idle
        }
    }
}

/// A view-only projection for sorting remote and local threads together. Never
/// persist host summaries or hand a remote-only ID to the local chat loader.
struct DesktopProjectHistory {
    var summaries: [ChatSession.Summary]
    private(set) var remote: [String: DesktopRuntimeThread] = [:]
    private(set) var remoteOnly: Set<String> = []

    private struct Key: Hashable {
        let machine: String
        let client: RuntimeProvider
        let id: UUID
    }

    init(project: UUID, local: [ChatSession.Summary], nativeIDs: [String: UUID], threads: [DesktopRuntimeThread]) {
        summaries = local.filter { $0.projectId == project }
        guard !threads.isEmpty else { return }
        var exact: [Key: DesktopRuntimeThread] = [:]
        var legacy: [Key: [DesktopRuntimeThread]] = [:]
        for thread in threads where thread.projectID == project {
            let chat = thread.conversation
            let turn = chat.latest.submission
            guard turn.agent == nil else { continue }
            let host = thread.session.machine.id
            for id in chat.runIDs + [chat.id] {
                exact[Key(machine: host, client: turn.provider, id: id)] = thread
            }
            for id in chat.legacyTaskIDs {
                legacy[Key(machine: host, client: turn.provider, id: id), default: []].append(thread)
            }
        }
        var represented = Set<String>()
        for index in summaries.indices {
            let local = summaries[index]
            guard local.agentProvider == .remote, let choice = RemoteAgentSelection(local.model),
                  let id = nativeIDs[local.id] ?? UUID(uuidString: local.id) else { continue }
            let key = Key(machine: choice.machineID, client: choice.client, id: id)
            // A board card can appear on unrelated roots. An ambiguous legacy
            // reference is never enough to select any one of them.
            let candidates = legacy[key]
            guard let match = exact[key] ?? (candidates?.count == 1 ? candidates?.first : nil) else { continue }
            represented.insert(match.id)
            remote[local.id] = match
            summaries[index].updatedAt = max(local.updatedAt, match.conversation.latest.created)
        }
        for thread in threads where thread.projectID == project && !represented.contains(thread.id) {
            let chat = thread.conversation
            remote[thread.id] = thread
            remoteOnly.insert(thread.id)
            summaries.append(ChatSession(id: thread.id, projectId: project, title: chat.title,
                createdAt: chat.latest.created, updatedAt: chat.latest.created, agentProvider: .remote).summary)
        }
    }
}
