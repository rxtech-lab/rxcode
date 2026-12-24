import UIKit

/// Keeps the app running for the short window iOS grants after backgrounding,
/// so a quick app switch or screen lock does not drop the desktop connection.
///
/// iOS decides the length of the window (around 30 seconds). Shortly before it
/// closes, `suspend` runs so the connection still ends cleanly instead of being
/// cut off by process suspension.
@MainActor
final class MobileBackgroundGrace {
    /// The UIKit background-task calls, replaceable in tests.
    struct System {
        /// Requests background time. Returns nil when the system declines.
        var begin: (_ onExpiration: @escaping @MainActor () -> Void) -> UIBackgroundTaskIdentifier?
        var end: (UIBackgroundTaskIdentifier) -> Void
        var remaining: () -> TimeInterval

        static let live = System(
            begin: { onExpiration in
                let id = UIApplication.shared.beginBackgroundTask(withName: "desktop-connection") {
                    // UIKit calls the expiration handler on the main thread.
                    MainActor.assumeIsolated { onExpiration() }
                }
                return id == .invalid ? nil : id
            },
            end: { UIApplication.shared.endBackgroundTask($0) },
            remaining: { UIApplication.shared.backgroundTimeRemaining }
        )
    }

    /// Time reserved for closing the connection before iOS suspends the app.
    static let shutdownMargin: TimeInterval = 5

    private let system: System
    private let pollInterval: Duration
    private var taskID: UIBackgroundTaskIdentifier?
    private var monitor: Task<Void, Never>?

    /// Whether the connection is currently being kept alive in the background.
    var isHolding: Bool { monitor != nil }

    init(system: System? = nil, pollInterval: Duration = .seconds(1)) {
        self.system = system ?? .live
        self.pollInterval = pollInterval
    }

    /// Starts the window. Returns false when the system grants no background
    /// time, in which case the caller must suspend immediately.
    /// - Parameters:
    ///   - suspend: Starts closing the connection. Runs at most once, and never after `cancel()`.
    ///   - drain: Waits until the connection has finished closing.
    func begin(suspend: @escaping @MainActor () -> Void, drain: @escaping @MainActor () async -> Void) -> Bool {
        guard !isHolding else { return true }
        // A previous window may still be draining; its time is no longer needed.
        cancel()
        guard let id = system.begin({ [weak self] in
            guard let self else { return }
            // Out of time: iOS terminates the app unless the task ends here.
            if self.stopMonitoring() { suspend() }
            self.end()
        }) else { return false }
        taskID = id
        monitor = Task { [weak self, pollInterval] in
            while let self, self.system.remaining() > Self.shutdownMargin {
                do { try await Task.sleep(for: pollInterval) } catch { return }
            }
            guard !Task.isCancelled, let self, self.stopMonitoring() else { return }
            suspend()
            await drain()
            // A newer window may have replaced this one while draining.
            if self.taskID == id { self.end() }
        }
        return true
    }

    /// Ends the window without suspending. Returns true when the connection
    /// was still being held.
    @discardableResult
    func cancel() -> Bool {
        let wasHolding = isHolding
        monitor?.cancel()
        monitor = nil
        end()
        return wasHolding
    }

    private func stopMonitoring() -> Bool {
        guard isHolding else { return false }
        monitor = nil
        return true
    }

    private func end() {
        guard let id = taskID else { return }
        taskID = nil
        system.end(id)
    }
}
