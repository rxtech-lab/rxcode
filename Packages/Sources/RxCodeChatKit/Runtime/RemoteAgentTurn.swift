import Foundation
import RuntimeProtocol
import RxCodeCore

extension PermissionMode {
    /// Auto is the host default. For other modes the host forwards requests
    /// to the app, which applies the user's local permission policy.
    public nonisolated var runtimeOverride: RuntimePermissionMode? {
        self == .auto ? nil : .ask
    }
}

/// Runs one chat message on a paired runtime and follows it until it ends.
///
/// Every run carries the conversation ID, so the runtime itself knows which run
/// to resume, even after this app restarts.
@MainActor
public final class RemoteAgentTurn {
    public enum Event: Sendable, Equatable {
        case text(String)
        case tool(String)
        case toolUpdate(RuntimeToolEvent)
    }

    typealias Request = @MainActor (RuntimeCommand) async throws -> RuntimeReply

    private let selection: RemoteAgentSelection
    private let project: UUID
    private let conversation: UUID
    private let machineName: String
    private let request: Request
    private let paged: Bool
    private let interval: Duration
    /// How long to keep trying to reach a runtime that stopped responding.
    private let patience: Duration
    private var approval: (id: UUID, task: Task<Void, Never>)?
    private var approvalFailure: Error?

    public convenience init(selection: RemoteAgentSelection, project: UUID, conversation: UUID) {
        let name = RuntimeDirectory.shared.machines.first { $0.id == selection.machineID }?.name
        self.init(
            selection: selection, project: project, conversation: conversation,
            machineName: name ?? String(localized: "Remote Runtime", bundle: .module),
            paged: RuntimeDirectory.shared.statuses[selection.machineID]?.allows(.conversationHistory) == true
        ) { try await RemoteAgents.request($0, on: selection.machineID) }
    }

    init(
        selection: RemoteAgentSelection, project: UUID, conversation: UUID, machineName: String,
        paged: Bool = false, interval: Duration = .seconds(1), patience: Duration = .seconds(120), request: @escaping Request
    ) {
        self.selection = selection
        self.project = project
        self.conversation = conversation
        self.machineName = machineName
        self.interval = interval
        self.patience = patience
        self.request = request
        self.paged = paged
    }

    /// Cancelling the calling task interrupts the agent on the runtime.
    public func run(
        prompt: String, permissionMode: PermissionMode = .auto, replacing abandoned: UUID? = nil, onEvent: (Event) -> Void,
        approve: @escaping @MainActor (_ id: UUID, _ detail: String) async -> Bool
    ) async throws {
        guard prompt.utf8.count < 128_000 else {
            throw RuntimeFailure(String(localized: "This message is too long for a remote runtime. Shorten it and try again.", bundle: .module))
        }
        let previous = try await resumableRun(replacing: abandoned)
        let submission = RuntimeSubmission(
            workspace: project, parent: previous?.latest.id, provider: selection.client,
            model: selection.model, prompt: prompt, taskID: paged ? nil : conversation,
            conversationID: paged ? previous?.id ?? conversation : nil,
            permissionMode: permissionMode.runtimeOverride)
        defer { approval?.task.cancel() }
        do {
            // The runtime deduplicates submission IDs, so a lost reply is safe to retry.
            let reply = try await retrying { try await self.request(.submit(submission)) }
            guard let run = reply.runs?.first else { throw RuntimeFailure("Missing acknowledgement") }
            try await follow(run, onEvent: onEvent, approve: approve)
        } catch {
            if Task.isCancelled || approvalFailure != nil { stop(submission.id) }
            if let failure = error as? RuntimeFailure, failure.message == "Unknown workspace" {
                throw RuntimeFailure(String(localized: "This project isn’t set up on \(machineName) yet. Select the model again to clone or link it.", bundle: .module))
            }
            throw error
        }
    }

    /// A running turn can belong to any paired device. Only an explicit
    /// replacement of that exact run is allowed to stop it.
    private func resumableRun(replacing abandoned: UUID?) async throws -> RuntimeConversation? {
        func latest() async throws -> RuntimeConversation? {
            let history = try await retrying {
                try await RuntimeHistory().refreshed(paged: self.paged, request: self.request)
            }
            let candidates = history.summaries.filter {
                let message = $0.latest.submission
                return message.workspace == project && message.provider == selection.client
                    && message.agent == nil && message.delegatedBy == nil
            }
            if let explicit = candidates.first(where: { $0.contains(conversation) }) { return explicit }
            let aliases = candidates.filter { $0.legacyTaskIDs.contains(conversation) }
            guard aliases.count <= 1 else {
                throw RuntimeFailure("Several older conversations match. Open the conversation on the runtime.")
            }
            return aliases.first
        }
        guard let thread = try await latest() else { return nil }
        let last = thread.latest
        if last.phase.active {
            guard abandoned == last.id else {
                throw RuntimeFailure("A turn is still running on \(machineName). Wait for it or stop it before sending.")
            }
            do { _ = try await request(.interrupt(last.id)) } catch let error as RuntimeFailure {
                guard let now = try await latest(), now.latest.id == last.id, !now.latest.phase.active else { throw error }
            }
        }
        guard last.session != nil else {
            throw RuntimeFailure("This turn has no resumable session. Start a new conversation.")
        }
        return thread
    }

    private func follow(
        _ first: RuntimeRun, onEvent: (Event) -> Void,
        approve: @escaping @MainActor (UUID, String) async -> Bool
    ) async throws {
        var run = first
        var seen = 0
        while true {
            for event in run.events where event.id > seen {
                seen = event.id
                switch event.kind {
                case .text: onEvent(.text(event.text))
                case .tool:
                    if let tool = event.tool { onEvent(.toolUpdate(tool)) }
                    else { onEvent(.tool(event.text)) }
                case .status, .decision, .changes: break
                }
            }
            switch run.phase {
            case .completed: return
            case .failed:
                if let failure = run.failure { throw RuntimeFailure(failure) }
                throw RuntimeFailure(String(localized: "The agent on \(machineName) stopped with an error. Check that it is signed in on that runtime, then try again.", bundle: .module))
            case .interrupted:
                throw RuntimeFailure(String(localized: "The agent was interrupted on \(machineName).", bundle: .module))
            case .accepted, .running, .waiting: break
            }
            answer(run.pending, of: run.id, approve: approve)
            try await Task.sleep(for: interval)
            if let approvalFailure { throw approvalFailure }
            let next = try await retrying { [seen] in try await self.request(.fetch(run.id, after: seen)) }
            guard let fresh = next.runs?.first else { throw RuntimeFailure("Unknown run") }
            run = fresh
        }
    }

    /// Asks without pausing the polling: the request can expire, or be answered on another device.
    private func answer(
        _ pending: RuntimeApproval?, of run: UUID, approve: @escaping @MainActor (UUID, String) async -> Bool
    ) {
        guard approval?.id != pending?.id else { return }
        approval?.task.cancel()
        approval = nil
        guard let pending else { return }
        approval = (pending.id, Task { [weak self] in
            let allow = await approve(pending.id, pending.detail)
            guard !Task.isCancelled, let self else { return }
            do {
                _ = try await self.retrying { try await self.request(.decide(run, approval: pending.id, allow: allow)) }
            } catch {
                guard !Task.isCancelled else { return }
                // A lost reply is retried, so the runtime may already have this answer.
                let current = try? await self.request(.fetch(run, after: 0)).runs?.first
                if current == nil || current?.pending?.id == pending.id { self.approvalFailure = error }
            }
        })
    }

    private func retrying<T: Sendable>(_ operation: @MainActor () async throws -> T) async throws -> T {
        let deadline = ContinuousClock.now + patience
        while true {
            try Task.checkCancellation()
            do { return try await operation() } catch let error as RuntimeFailure { throw error } catch {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else {
                    throw RuntimeFailure(String(localized: "Lost the connection to \(machineName). The agent may still be working there.", bundle: .module))
                }
                try await Task.sleep(for: interval)
            }
        }
    }

    /// Finds the run by submission, because cancelling can beat the acknowledgement.
    private func stop(_ submission: UUID) {
        let request = request
        let paged = paged
        Task {
            guard let run = try? await RuntimeHistory().refreshed(paged: paged, request: request)
                .runs.first(where: { $0.submission.id == submission }),
                  run.phase.active else { return }
            _ = try? await request(.interrupt(run.id))
        }
    }
}
