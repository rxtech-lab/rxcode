import AppKit
import Foundation
import Observation
import RxCodeCore
import SwiftTerm
import os

/// Status of a `RunTask`. Drives the status badge in the inspector dropdown
/// and the toolbar stop-button visibility.
enum RunTaskStatus: Sendable, Equatable {
    case starting
    case running
    case succeeded
    case failed(Int32)
    case signaled(Int32)
    case stopped

    var isTerminal: Bool {
        switch self {
        case .starting, .running: return false
        case .succeeded, .failed, .signaled, .stopped: return true
        }
    }

    var label: String {
        switch self {
        case .starting: return "starting"
        case .running: return "running"
        case .succeeded: return "done"
        case .failed(let code): return "exit \(code)"
        case .signaled(let sig): return "signal \(sig)"
        case .stopped: return "stopped"
        }
    }
}

/// Decode the raw `waitpid(2)` status that SwiftTerm passes through. POSIX
/// status is a packed 16-bit value: bits 8–15 are the exit code when the
/// process exited normally; bits 0–6 hold the signal when it was killed.
/// Without this decode, a normal `exit 1` shows up as `256`, etc.
enum WaitStatus: Equatable {
    case exited(Int32)
    case signaled(Int32)

    init(rawStatus: Int32) {
        let signal = rawStatus & 0x7F
        if signal == 0 {
            self = .exited((rawStatus >> 8) & 0xFF)
        } else if signal == 0x7F {
            // Stopped (WIFSTOPPED) — surface as exit 0 since we don't pause.
            self = .exited(0)
        } else {
            self = .signaled(signal)
        }
    }
}

/// One in-flight (or recently-finished) execution of a `RunProfile`. The
/// `terminalView` is created up-front when the task starts so output keeps
/// buffering even when the inspector tab is not visible.
@MainActor
@Observable
final class RunTask: Identifiable {
    let id = UUID()
    let profile: RunProfile
    let project: Project
    let startedAt = Date()
    private(set) var context: RunContext
    var status: RunTaskStatus = .starting
    var exitCode: Int32?
    var endpoints: [RunEndpoint] = []
    var routingIssue: String? { endpoints.lazy.compactMap(\.issue).first }
    var detecting = false
    var retryRouting = false
    var hostRejected = false
    var problem: String?
    var resolvedCwd: String
    var terminalOutputTail = ""
    private(set) var terminalView = LocalProcessTerminalView(frame: .zero)

    @ObservationIgnored private var delegate: RunTaskTerminalDelegate?
    @ObservationIgnored var worker: Task<Void, Never>?
    @ObservationIgnored var detector: RunServiceDetector?
    @ObservationIgnored var lifetime: RunLifetime
    @ObservationIgnored var attemptedPorts = Set<Int>()
    @ObservationIgnored var attemptStarted = ContinuousClock.now
    @ObservationIgnored var assignedPort: Int?
    @ObservationIgnored var plan: RunLaunchPlan?

    var logURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("rxcode-run-\(context.executionID).log")
    }

    init(profile: RunProfile, project: Project, context: RunContext) {
        self.profile = profile
        self.project = project
        self.context = context
        self.lifetime = RunLifetime(context.executionID)
        resolvedCwd = RunTaskExecutor.resolveWorkingDirectory(profile.bash.workingDirectory, projectPath: context.checkoutRoot)
        Self.applyTheme(to: terminalView)
    }

    func prepareRetry() {
        context = context.relaunched()
        lifetime = RunLifetime(context.executionID)
        status = .starting
        terminalOutputTail = ""
        terminalView = LocalProcessTerminalView(frame: .zero)
        Self.applyTheme(to: terminalView)
    }

    func launch(script: String, environment: [String: String], onExit: @escaping @Sendable (Int32) -> Void) -> pid_t {
        let delegate = RunTaskTerminalDelegate(onTerminated: onExit)
        self.delegate = delegate
        terminalView.processDelegate = delegate
        attemptStarted = .now
        terminalView.startProcess(
            executable: "/bin/zsh", args: ["-lc", script],
            environment: environment.map { "\($0.key)=\($0.value)" },
            currentDirectory: resolvedCwd
        )
        return terminalView.process?.shellPid ?? 0
    }

    /// Read only the end of the file, even for a long-running compiler or dev server.
    nonisolated static func readOutput(_ url: URL) async -> String {
        await Task.detached(priority: .utility) {
            guard let file = try? FileHandle(forReadingFrom: url) else { return "" }
            defer { try? file.close() }
            guard let size = try? file.seekToEnd() else { return "" }
            try? file.seek(toOffset: size > 80_000 ? size - 80_000 : 0)
            let data = (try? file.read(upToCount: 80_000)) ?? Data()
            return String(String(decoding: data, as: UTF8.self).suffix(20_000))
        }.value
    }

    private static func applyTheme(to tv: LocalProcessTerminalView) {
        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        tv.nativeBackgroundColor = isDark
            ? NSColor(red: 0x1A/255.0, green: 0x1A/255.0, blue: 0x18/255.0, alpha: 1)
            : NSColor(red: 0xE8/255.0, green: 0xE5/255.0, blue: 0xDC/255.0, alpha: 1)
        tv.nativeForegroundColor = isDark
            ? NSColor(red: 0xCC/255.0, green: 0xC9/255.0, blue: 0xC0/255.0, alpha: 1)
            : NSColor(red: 0x3C/255.0, green: 0x39/255.0, blue: 0x29/255.0, alpha: 1)
    }
}

private final class RunTaskTerminalDelegate: NSObject, LocalProcessTerminalViewDelegate {
    nonisolated(unsafe) let onTerminated: (Int32) -> Void

    init(onTerminated: @escaping (Int32) -> Void) {
        self.onTerminated = onTerminated
    }

    nonisolated func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    nonisolated func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    nonisolated func processTerminated(source: TerminalView, exitCode: Int32?) {
        onTerminated(exitCode ?? -1)
    }
}

extension RunService {
    /// Test seam so unit tests can exercise status decoding without spawning
    /// a real subprocess.
    static func statusFromRawWaitpid(_ raw: Int32) -> RunTaskStatus {
        switch WaitStatus(rawStatus: raw) {
        case .exited(let code):
            return code == 0 ? .succeeded : .failed(code)
        case .signaled(let sig):
            return .signaled(sig)
        }
    }
}

/// Owns running tasks for the whole app. One instance lives on
/// `AppState.runService` so the toolbar, inspector, and dropdown all read
/// the same source of truth.
@MainActor
@Observable
final class RunService {

    private let logger = Logger(subsystem: "com.claudework", category: "RunService")
    var onTasksChanged: (() -> Void)?

    /// Most-recent task first. Includes finished tasks so the inspector
    /// dropdown can show their output until cleared.
    private(set) var tasks: [RunTask] = []

    /// Tasks still alive — drives toolbar stop-button visibility.
    var activeTasks: [RunTask] {
        tasks.filter { !$0.status.isTerminal }
    }

    /// Include retained runs so toolbar and inspector labels stay consistent.
    func displayName(for profile: RunProfile, project: Project) -> String {
        let hasDuplicate = tasks.contains {
            $0.profile.name == profile.name && $0.project.id != project.id
        }
        return hasDuplicate ? "\(profile.name) (\(project.name))" : profile.name
    }

    private let routes: RunRouteRegistry
    @ObservationIgnored private var cleanups: [RunInstanceKey: (UUID, Task<Void, Never>)] = [:]
    @ObservationIgnored private var retirement: Task<Void, Never>?

    init(routes: RunRouteRegistry = .shared) { self.routes = routes }

    func displayName(for task: RunTask) -> String {
        let base = displayName(for: task.profile, project: task.project)
        let key = task.context.key
        let siblings = tasks.filter { $0.profile.id == task.profile.id && $0.project.id == task.project.id && $0.id != task.id }
        guard key.linkedRoot != nil || !siblings.isEmpty else { return base }
        let duplicate = siblings.contains { $0.context.key.checkoutLabel == key.checkoutLabel }
        return "\(base) · \(duplicate ? task.context.checkoutRoot : key.checkoutLabel)"
    }

    @discardableResult
    func start(profile: RunProfile, project: Project, checkout: String? = nil) -> RunTask {
        start(profile: profile, project: project, context: RunContext(project: project, profileID: profile.id, checkout: checkout))
    }

    @discardableResult
    func rerun(taskID: UUID, updatedProfile: RunProfile? = nil) -> RunTask? {
        guard let previous = task(id: taskID) else { return nil }
        return start(profile: updatedProfile ?? previous.profile, project: previous.project, context: previous.context.relaunched())
    }

    private func start(profile: RunProfile, project: Project, context: RunContext) -> RunTask {
        let index = tasks.firstIndex { $0.context.key == context.key }
        if let index { stop(tasks.remove(at: index)) }
        let task = RunTask(profile: profile, project: project, context: context)
        tasks.insert(task, at: index ?? 0)
        schedule(task)
        onTasksChanged?()
        return task
    }

    private func schedule(_ task: RunTask) {
        let prior = cleanups[task.context.key]?.1
        let pending = retirement
        task.worker = Task { [weak self, weak task] in
            await prior?.value
            await pending?.value
            guard let self, let task, task.lifetime.isActive else { return }
            await self.launch(task)
        }
    }

    private func launch(_ task: RunTask) async {
        let context = task.context
        let lifetime = task.lifetime
        let profile = task.profile
        let project = task.project
        let root = context.checkoutRoot
        let file = task.logURL
        let marker = file.appendingPathExtension("pid")
        do {
            let (plan, environment) = try await Task.detached(priority: .userInitiated) {
                var directory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: root, isDirectory: &directory), directory.boolValue else {
                    throw RunLaunchError("Checkout is missing at \(root). Restore it before rerunning.")
                }
                if context.key.linkedRoot != nil {
                    let trees = try await GitWorktreeService.shared.listWorktrees(baseRepo: URL(fileURLWithPath: project.path))
                    guard trees.contains(where: { $0.canOpen && RunInstanceKey.canonical($0.path.path) == root }) else {
                        throw RunLaunchError("This checkout no longer belongs to \(project.name). Select a registered worktree.")
                    }
                }
                let preset = profile.bash.environments.first { $0.id == profile.bash.activePresetId }
                    ?? profile.bash.environments.first
                let env = RunTaskExecutor.resolveEnvironment(
                    preset: preset, projectPath: root, baseEnvironment: ProcessInfo.processInfo.environment
                )
                return (RunLaunchPlan(profile: profile, projectPath: root), env)
            }.value
            guard lifetime.isActive else { return }
            task.plan = plan
            let enabled = profile.routing.mode != .disabled
            task.detecting = plan.recognized
            var port: Int?
            if enabled {
                let router = await routes.routerPort
                port = try await routes.allocator.reserve(preferred: plan.preferredPort,
                                                          excluding: task.attemptedPorts.union([router]),
                                                          executionID: lifetime.id)
            }
            guard lifetime.isActive else {
                await routes.allocator.release(executionID: lifetime.id)
                return
            }
            task.assignedPort = port
            if let port { task.attemptedPorts.insert(port) }
            let script = RunTaskExecutor.buildWrapperScript(
                profile: profile, projectPath: root, outputLogPath: file.path,
                launchPlan: plan, port: port, executionID: enabled ? lifetime.id : nil, markerURL: enabled ? marker : nil
            )
            let pid = task.launch(script: script, environment: environment) { [weak self, weak task] status in
                Task { @MainActor in
                    guard let self, let task, lifetime.isActive else { return }
                    self.finished(task, rawStatus: status)
                }
            }
            guard pid > 1 else { throw RunLaunchError("Couldn’t start the command. Check the working directory.") }
            let detector = RunServiceDetector(wrapperPID: pid, executionID: lifetime.id, command: plan.command, markerURL: marker)
            task.detector = detector
            task.status = .running
            onTasksChanged?()
            task.worker = Task { [weak self, weak task] in
                var identifiers: [Int: String] = [:]
                var lastDiscovery: ContinuousClock.Instant?
                while lifetime.isActive && !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(300))
                    guard let self, let task, lifetime.isActive else { return }
                    let output = await RunTask.readOutput(file)
                    guard lifetime.isActive else { return }
                    if task.terminalOutputTail != output {
                        task.terminalOutputTail = output
                        self.onTasksChanged?()
                    }
                    guard enabled else { continue }
                    let delay: Duration = lastDiscovery == nil || (task.detecting && task.attemptStarted.duration(to: .now) < .seconds(8))
                        ? .milliseconds(250) : .seconds(1)
                    if let lastDiscovery, lastDiscovery.duration(to: .now) < delay { continue }
                    lastDiscovery = .now
                    let listeners = await detector.discover(output: output)
                    guard lifetime.isActive else { return }
                    let services = Self.serviceMap(listeners, known: &identifiers, configured: profile.routing.serviceIDs)
                    if !listeners.isEmpty {
                        await self.routes.allocator.reconcile(ports: Set(listeners.map(\.port)), executionID: lifetime.id)
                    }
                    guard lifetime.isActive else { return }
                    if task.routingIssue != nil, !task.retryRouting,
                       Set(task.endpoints.map(\.listener)) == Set(services.values) { continue }
                    task.retryRouting = false
                    let endpoints = await self.routes.publish(
                        services: services, context: context, project: project.name, profile: profile,
                        detector: detector, lifetime: lifetime
                    )
                    let rejected = await self.routes.hostRejected(lifetime.id)
                    guard lifetime.isActive else { return }
                    if !endpoints.isEmpty {
                        task.detecting = false
                        if task.endpoints != endpoints { task.endpoints = endpoints }
                    } else if !task.endpoints.isEmpty {
                        task.detecting = true
                    }
                    if rejected { task.hostRejected = true }
                }
            }
        } catch {
            guard lifetime.isActive else { return }
            task.problem = error.localizedDescription
            task.terminalOutputTail = "[rxcode] \(error.localizedDescription)"
            task.terminalView.feed(text: task.terminalOutputTail + "\r\n")
            task.status = .failed(1)
            task.exitCode = 1
            cleanup(task)
            onTasksChanged?()
        }
    }

    private static func serviceMap(_ listeners: [RunListener], known: inout [Int: String],
                                   configured: [Int: String]) -> [String: RunListener] {
        var result: [String: RunListener] = [:]
        var ports = Set<Int>()
        if let single = listeners.first, Set(listeners.map(\.port)).count == 1,
           configured[single.port] == nil, known.values.allSatisfy({ $0 == "primary" }) {
            known = [single.port: "primary"]
        }
        for listener in listeners where ports.insert(listener.port).inserted {
            let port = listener.port
            let named = configured[port]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var id = named.isEmpty ? known[port] ?? (known.values.contains("primary") ? "port-\(port)" : "primary") : "service-\(named)"
            if result[id] != nil { id = "port-\(port)" }
            known[port] = id
            result[id] = listener
        }
        return result
    }

    func stopMobileRequest(taskID: UUID?, projectID: UUID?, profileID: UUID?) -> (RunTask?, String?) {
        let matches = activeTasks.filter { task in
            if let taskID { return task.id == taskID }
            return task.project.id == projectID && task.profile.id == profileID
        }
        guard let match = matches.first else { return (nil, "No matching running task was found.") }
        guard matches.count == 1 else {
            return (nil, "This profile is running in multiple checkouts. Select the specific running task to stop.")
        }
        stop(taskId: match.id)
        return (match, nil)
    }

    func stop(taskId: UUID) {
        if let task = task(id: taskId) { stop(task) }
        onTasksChanged?()
    }

    private func stop(_ task: RunTask) {
        guard !task.status.isTerminal else { return }
        task.status = .stopped
        cleanup(task)
    }

    func stopAll() {
        for task in activeTasks { stop(task) }
        onTasksChanged?()
    }

    func shutdown() async {
        stopAll()
        for (_, job) in cleanups.values { await job.value }
        await retirement?.value
    }

    func retire(_ removal: RunRemoval) {
        for task in tasks where removal.matches(task.context.key) { stop(task) }
        tasks.removeAll { removal.matches($0.context.key) }
        let previous = retirement
        retirement = Task { [routes, logger] in
            await previous?.value
            do { try await routes.retire(removal) }
            catch { logger.error("Couldn’t retire run addresses: \(error.localizedDescription)") }
        }
        onTasksChanged?()
    }

    /// Serialize cleanup even when Stop, Clear and several new starts arrive in one run-loop turn.
    private func cleanup(_ task: RunTask) {
        let lifetime = task.lifetime
        let key = task.context.key
        let file = task.logURL
        lifetime.cancel()
        task.worker?.cancel()
        task.worker = nil
        task.detecting = false
        task.endpoints.removeAll { $0.url == nil }
        let prior = cleanups[key]?.1
        let job = Task { [weak self, routes, detector = task.detector, task] in
            await prior?.value
            await routes.deactivate(lifetime.id)
            await detector?.terminate()
            await routes.allocator.release(executionID: lifetime.id)
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: file.appendingPathExtension("pid"))
            // Retain SwiftTerm through process teardown so it can reap its child.
            withExtendedLifetime(task) {}
            if self?.cleanups[key]?.0 == lifetime.id { self?.cleanups.removeValue(forKey: key) }
        }
        cleanups[key] = (lifetime.id, job)
        task.detector = nil
    }

    private func finished(_ task: RunTask, rawStatus: Int32) {
        let lifetime = task.lifetime
        let file = task.logURL
        let quick = task.attemptStarted.duration(to: .now) < .seconds(10)
        task.worker?.cancel()
        task.worker = Task { [weak self, weak task] in
            // tee can finish writing the final line just after waitpid.
            try? await Task.sleep(for: .milliseconds(60))
            let output = await RunTask.readOutput(file)
            guard let self, let task, lifetime.isActive else { return }
            task.terminalOutputTail = output
            let status = Self.statusFromRawWaitpid(rawStatus)
            self.cleanup(task)
            if status != .succeeded, task.profile.routing.mode != .disabled, task.endpoints.isEmpty,
               let plan = task.plan, let port = task.assignedPort,
               let conflict = Self.portConflict(output, expected: plan.fixedPort ?? port) {
                if quick && plan.injectsPort && conflict == port && task.attemptedPorts.count < 3
                    && task.profile.beforeSteps.isEmpty && task.profile.afterSteps.isEmpty {
                    task.prepareRetry()
                    self.schedule(task)
                    return
                }
                let label = conflict.map { "Port \($0)" } ?? "The server port"
                task.problem = "\(label) is in use. Set a port variable or use $RXCODE_PORT in Run Configuration, then rerun."
            }
            switch WaitStatus(rawStatus: rawStatus) {
            case .exited(let code): task.exitCode = code
            case .signaled(let signal): task.exitCode = 128 + signal
            }
            task.status = status
            self.onTasksChanged?()
        }
    }

    /// Distinguish an unnumbered conflict (guidance only) from evidence for a safe retry.
    private static func portConflict(_ output: String, expected: Int) -> Int?? {
        for line in output.lowercased().components(separatedBy: .newlines) {
            guard line.contains("eaddrinuse") || line.contains("address already in use")
                || (line.contains("port ") && line.contains("in use")) else { continue }
            let numbers = line.components(separatedBy: CharacterSet.decimalDigits.inverted).compactMap(Int.init)
            return .some(numbers.contains(expected) ? expected : nil)
        }
        return nil
    }

    func task(id: UUID) -> RunTask? {
        tasks.first { $0.id == id }
    }

    /// Moves a task into another task's slot, or to the end when `target` is nil.
    func move(taskId: UUID, to target: UUID?) {
        guard tasks.moveTab(taskId, to: target) != nil else { return }
        onTasksChanged?()
    }

    /// Remove a finished task from the list. No-op while running.
    func remove(taskId: UUID) {
        guard let idx = tasks.firstIndex(where: { $0.id == taskId }),
              tasks[idx].status.isTerminal else { return }
        tasks.remove(at: idx)
        onTasksChanged?()
    }

    /// Remove every finished task. Active tasks are left in place.
    func clearFinished() {
        tasks.removeAll { $0.status.isTerminal }
        onTasksChanged?()
    }

}

private nonisolated struct RunLaunchError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
