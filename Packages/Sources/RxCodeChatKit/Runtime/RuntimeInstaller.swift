import Foundation
import RuntimeProtocol

/// Follows a provider installation to its result. npm can run for longer than a
/// single request may take, so a lost reply does not mean that it failed.
struct RuntimeInstaller {
    let machine: String
    /// Whether the provider was available before this installation.
    let installed: Bool
    let request: (RuntimeCommand) async throws -> RuntimeReply
    var pause: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    var now: () -> Date = { Date() }

    func install(_ provider: RuntimeProvider, version: String? = nil,
                 progress: (RuntimeInstallation.Progress) -> Void = { _ in }) async throws {
        try await perform(version.map { .installRegistry(provider, version: $0) } ?? .install(provider),
                          provider, progress: progress)
    }

    func uninstall(_ provider: RuntimeProvider) async throws {
        try await perform(.uninstall(provider), provider, uninstalling: true)
    }

    private func perform(_ command: RuntimeCommand, _ provider: RuntimeProvider, uninstalling: Bool = false,
                         progress: (RuntimeInstallation.Progress) -> Void = { _ in }) async throws {
        var id: UUID?
        var interval = Duration.seconds(3)
        func observe(_ job: RuntimeInstallation) {
            id = job.id
            if let update = job.progress, !job.finished {
                interval = .milliseconds(750)
                progress(update)
            }
        }
        do {
            // Runtime 0.1.0 replies after npm exits, without an installation.
            guard let started = try await request(command).installation else {
                if uninstalling { throw RuntimeFailure("Update the runtime to uninstall agents.") }
                return
            }
            if started.finished {
                if let error = started.error { throw RuntimeFailure(error) }
                return
            }
            observe(started)
        } catch {
            guard Self.uncertain(error) else { throw error }
        }
        // The runtime stops npm after ten minutes. 0.1.0 has no limit and can't report a failure.
        let start = now()
        while now().timeIntervalSince(start) < (id == nil ? 300 : 660) {
            try await pause(interval)
            let status: RuntimeStatus
            do {
                guard let value = try await request(.status).status else { continue }
                status = value
            } catch {
                guard Self.uncertain(error) else { throw error }
                continue
            }
            if let current = status.installation, current.id == id || (id == nil && current.provider == provider && (current.uninstalling == true) == uninstalling) {
                observe(current)
                guard current.finished else { continue }
                if let error = current.error { throw RuntimeFailure(error) }
                return
            }
            if id != nil {
                throw RuntimeFailure("The runtime restarted during the operation. Try again.")
            }
            if uninstalling {
                if !status.installed.contains(provider) { return }
                throw RuntimeFailure("Uninstall could not be confirmed. Refresh the agent list and try again.")
            }
            if installed {
                throw RuntimeFailure(
                    "\(provider.name) may still be updating on \(machine). This runtime version can't report when it finishes."
                )
            }
            if status.installed.contains(provider) { return }
        }
        if uninstalling { throw RuntimeFailure("Uninstall timed out. Check the agent list on the server.") }
        throw RuntimeFailure(
            "\(provider.name) didn't finish installing on \(machine). Check Node.js, npm and network access there, then try again."
        )
    }

    /// The runtime may have accepted the command even though no reply arrived.
    private static func uncertain(_ error: Error) -> Bool {
        if let error = error as? URLError {
            return error.code == .timedOut || error.code == .networkConnectionLost
        }
        // The relay retry of a command that the direct route already delivered.
        return (error as? RuntimeFailure)?.message == "Request already processed"
    }
}
