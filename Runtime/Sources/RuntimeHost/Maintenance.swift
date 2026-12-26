import Foundation
import RuntimeProtocol

extension Runtime {
    var canUpdate: Bool {
        ProcessInfo.processInfo.environment["RXCODE_MANAGED"] == "1"
            && RuntimeDistribution.hasStableKey
    }

    func checkIdle() throws {
        sweep()
        guard !installing, logins.isEmpty, cloning.isEmpty, streams.isEmpty,
            (invitation?.expires ?? .distantPast) <= Date(),
            !runs.values.contains(where: { $0.phase.active })
        else { throw RuntimeFailure("Runtime is busy") }
    }

    public func pause(scheduled: Bool) throws {
        try checkIdle()
        if scheduled, !(state.schedule ?? RuntimeSchedule()).eligible(at: .now) {
            throw RuntimeFailure("Outside maintenance window")
        }
        paused = true
    }
    public func resume() { paused = false }

    public func automaticCheck() throws {
        guard canUpdate, !paused, (state.schedule ?? RuntimeSchedule()).eligible(at: .now) else {
            return
        }
        if let last = state.lastCheck, Date().timeIntervalSince(last) < 3600 { return }
        try checkIdle()
        var next = state
        next.lastCheck = .now
        try commit(next)
        try launchMaintenance("scheduled")
    }

    func launchMaintenance(_ operation: String) throws {
        guard canUpdate, !paused else {
            throw RuntimeFailure("Updates require a managed service and a trusted release key.")
        }
        try checkIdle()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/systemd-run")
        let binary = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            ".local/lib/rxcode/current/rxcode-service")
        process.arguments = [
            "--user", "--collect", "--unit=rxcode-maintenance", binary.path, operation,
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw RuntimeFailure("Could not start maintenance")
        }
    }
}
