import Foundation

/// One headless shell command. Keeps a bounded tail of combined output.
nonisolated final class BackgroundShellRun: @unchecked Sendable {
    enum Launch {
        case agent
        case bash(environment: [String: String])
    }

    struct Outcome: Sendable {
        let exitCode: Int32
        let output: String
        let timedOut: Bool
        let cancelled: Bool
    }

    /// Bytes of output kept; older output is dropped.
    static let outputLimit = 64 * 1024

    private let lock = NSLock()
    private var buffer = Data()
    private var droppedBytes = 0
    private var process: Process?
    private var wasCancelled = false
    private var didTimeOut = false

    let command: String
    let workingDirectory: String
    let timeout: Duration
    private let launch: Launch

    init(command: String, workingDirectory: String, timeout: Duration, launch: Launch = .agent) {
        self.command = command
        self.workingDirectory = workingDirectory
        self.timeout = timeout
        self.launch = launch
    }

    /// Runs the command to completion. Safe to call once.
    @concurrent func run() async -> Outcome {
        let process = Process()
        let pipe = Pipe()
        switch launch {
        case .agent:
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-lc", command]
            var environment = ProcessInfo.processInfo.environment
            environment["RXCODE_AGENT_BACKGROUND_TASK"] = "1"
            process.environment = environment
        case .bash(let environment):
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = ["-c", command]
            process.environment = environment
        }
        process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory, isDirectory: true)
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        if let early = lock.withLock({ () -> Outcome? in
            self.process = process
            guard wasCancelled || didTimeOut else { return nil }
            return Outcome(exitCode: -1, output: "", timedOut: didTimeOut, cancelled: wasCancelled)
        }) { return early }

        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else {
            return Outcome(exitCode: -1, output: "Could not read command output.", timedOut: false, cancelled: false)
        }
        let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "RxCode.shell.output"))
        reader.setEventHandler { self.drain(fd) }
        reader.activate()

        let exitCode: Int32 = await withCheckedContinuation { continuation in
            process.terminationHandler = { finished in
                continuation.resume(returning: finished.terminationStatus)
            }
            do {
                try process.run()
                // Cancellation can arrive between publishing the Process and launch.
                if lock.withLock({ wasCancelled || didTimeOut }) { terminate(process) }
            } catch {
                process.terminationHandler = nil
                try? pipe.fileHandleForWriting.close()
                self.append(Data("Failed to start: \(error.localizedDescription)\n".utf8))
                continuation.resume(returning: -1)
            }
        }
        // Finish the last read after any in-flight handler. A descendant may
        // still own a write descriptor, so don't wait for EOF.
        await withCheckedContinuation { continuation in
            reader.setCancelHandler {
                self.drain(fd)
                try? pipe.fileHandleForReading.close()
                continuation.resume()
            }
            reader.cancel()
        }

        return lock.withLock {
            Outcome(exitCode: exitCode, output: tailText(), timedOut: didTimeOut, cancelled: wasCancelled)
        }
    }

    /// Starts the timeout clock; call alongside `run()`.
    func startTimeout() -> Task<Void, Never> {
        Task.detached { [weak self, timeout] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, let self else { return }
            self.stop(timedOut: true)
        }
    }

    func cancel() { stop(timedOut: false) }

    /// The output so far, for live inspection.
    func currentOutput() -> String {
        lock.withLock { tailText() }
    }

    private func stop(timedOut: Bool) {
        let process: Process? = lock.withLock {
            if timedOut { didTimeOut = true } else { wasCancelled = true }
            return self.process
        }
        if let process { terminate(process) }
    }

    private func terminate(_ process: Process) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        let child: RunProcess? = if case .bash = launch { RunProcess(pid, parent: getpid()) } else { nil }
        if child?.leadsGroup == true {
            kill(-pid, SIGTERM)
        } else {
            process.terminate()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
            guard process.isRunning else { return }
            kill(child?.leadsGroup == true ? -pid : pid, SIGKILL)
        }
    }

    private func drain(_ fd: Int32) {
        var bytes = [UInt8](repeating: 0, count: 8192)
        // Bound each pass so a continuous writer can't starve cancellation.
        for _ in 0..<32 {
            let count = read(fd, &bytes, bytes.count)
            guard count > 0 else { return }
            append(Data(bytes.prefix(count)))
        }
    }

    private func append(_ data: Data) {
        lock.withLock {
            buffer.append(data)
            if buffer.count > Self.outputLimit {
                let overflow = buffer.count - Self.outputLimit
                droppedBytes += overflow
                buffer.removeFirst(overflow)
            }
        }
    }

    /// Caller holds `lock`.
    private func tailText() -> String {
        let text = String(decoding: buffer, as: UTF8.self)
        return droppedBytes > 0 ? "…(\(droppedBytes) earlier bytes omitted)\n" + text : text
    }
}
