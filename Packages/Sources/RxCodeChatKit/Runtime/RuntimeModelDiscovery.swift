import Foundation
import RuntimeProtocol

/// The host owns the account-specific TTL. Share one status poller between
/// desktop and mobile picker surfaces within each directory.
@MainActor
final class RuntimeModelDiscovery {
    private struct Load {
        let provider: RuntimeProvider?
        let task: Task<Void, Error>
    }
    private var loads: [String: Load] = [:]

    func cancel(on machineID: String) {
        loads.removeValue(forKey: machineID)?.task.cancel()
    }

    func load(
        on machine: ExecutionMachine, reloading provider: RuntimeProvider? = nil,
        interval: Duration = .seconds(1),
        request: @escaping @MainActor (RuntimeCommand) async throws -> RuntimeStatus
    ) async throws {
        try Task.checkCancellation()
        while let pending = loads[machine.id] {
            if provider == nil || pending.provider == provider {
                return try await pending.task.value
            }
            // An explicit retry for another provider still needs its own command.
            _ = await pending.task.result
            guard !pending.task.isCancelled else { throw CancellationError() }
            try Task.checkCancellation()
        }
        let task = Task {
            defer { if !Task.isCancelled { loads[machine.id] = nil } }
            try Task.checkCancellation()
            // A previous status can predate an installation, account switch,
            // or expiry. Always ask the host before deciding there is no work.
            var status = try await request(provider.map(RuntimeCommand.refreshModels) ?? .status)
            let deadline = ContinuousClock.now + .seconds(35)
            while status.models?.contains(where: \.loading) == true {
                guard ContinuousClock.now < deadline else {
                    throw RuntimeFailure(String(localized: "Model discovery timed out on \(machine.name).", bundle: .module))
                }
                try await Task.sleep(for: interval)
                status = try await request(.status)
            }
        }
        loads[machine.id] = Load(provider: provider, task: task)
        try await task.value
    }
}
