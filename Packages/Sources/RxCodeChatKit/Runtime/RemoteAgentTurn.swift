import Foundation
import RuntimeProtocol
import RxCodeCore

/// Runs one chat message on a paired runtime and follows it until it ends.
///
/// Every run carries the conversation ID, so the runtime itself knows which run
/// to resume, even after this app restarts.
@MainActor
public final class RemoteAgentTurn {
    public enum Event: Sendable, Equatable {
        case text(String)
        case tool(String)
    }

    typealias Request = @MainActor (RuntimeCommand) async throws -> RuntimeReply

    private let selection: RemoteAgentSelection
    private let project: UUID
    private let conversation: UUID
    private let machineName: String
    private let request: Request
    private let interval: Duration
    /// How long to keep trying to reach a runtime that stopped responding.
    private let patience: Duration
    private var approval: (id: UUID, task: Task<Void, Never>)?
    private var approvalFailure: Error?

    public convenience init(selection: RemoteAgentSelection, project: UUID, conversation: UUID) {
        let name = RuntimeDirectory.shared.machines.first { $0.id == selection.machineID }?.name
        self.init(
            selection: selection, project: project, conversation: conversation,
            machineName: name ?? String(localized: "Remote Runtime", bundle: .module)
        ) { try await RemoteAgents.request($0, on: selection.machineID) }
    }

    init(
        selection: RemoteAgentSelection, project: UUID, conversation: UUID, machineName: String,
        interval: Duration = .seconds(1), patience: Duration = .seconds(120), request: @escaping Request
    ) {
        self.selection = selection
        self.project = project
        self.conversation = conversation
        self.machineName = machineName
        self.interval = interval
        self.patience = patience
        self.request = request
    }

    /// Cancelling the calling task interrupts the agent on the runtime.
    public func run(
        prompt: String, onEvent: (Event) -> Void,
        approve: @escaping @MainActor (_ id: UUID, _ detail: String) async -> Bool
    ) async throws {
        guard prompt.utf8.count < 128_000 else {
            throw RuntimeFailure(String(localized: "This message is too long for a remote runtime. Shorten it and try again.", bundle: .module))
        }
        let submission = RuntimeSubmission(
            workspace: project, parent: try await resumableRun(), provider: selection.client,
            model: selection.model, prompt: prompt, taskID: conversation)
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

    /// The last run of this conversation, when the selected client can continue it.
    private func resumableRun() async throws -> UUID? {
        func latest() async throws -> RuntimeRun? {
            try await retrying { try await self.request(.runs) }.runs?
                .filter { $0.submission.taskID == self.conversation }
                .max { $0.created < $1.created }
        }
        guard var last = try await latest() else { return nil }
        if last.phase.active {
            // It outlived the app that started it. A new message replaces a running turn, as it does locally.
            do { _ = try await request(.interrupt(last.id)) } catch let error as RuntimeFailure {
                // It may have finished in the meantime.
                guard let now = try await latest(), !now.phase.active else { throw error }
                last = now
            }
        }
        guard last.session != nil, last.submission.workspace == project, last.submission.agent == nil,
              last.submission.provider == selection.client else { return nil }
        return last.id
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
                case .tool: onEvent(.tool(event.text))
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
        Task {
            guard let run = try? await request(.runs).runs?.first(where: { $0.submission.id == submission }),
                  run.phase.active else { return }
            _ = try? await request(.interrupt(run.id))
        }
    }
}
