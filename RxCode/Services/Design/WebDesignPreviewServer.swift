import Darwin
import Foundation
import RxCodeCore

/// Serializes non-blocking reads, EOF completion, and descriptor closure on one queue
/// so process termination cannot race ahead of buffered pipe output.
private nonisolated final class PipeReader: @unchecked Sendable {
    private let queue: DispatchQueue
    private let handle: FileHandle
    private let source: DispatchSourceRead
    private var storage = Data()
    private var closed = false
    private var waiter: (continuation: CheckedContinuation<Data, Never>, timeout: DispatchWorkItem)?

    init(handle: FileHandle, label: String) {
        self.queue = DispatchQueue(label: label)
        self.handle = handle
        let fd = handle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        self.source = source
        source.setEventHandler { [weak self] in
            self?.readAvailable()
        }
        source.setCancelHandler { [handle] in
            try? handle.close()
        }
        source.resume()
    }

    private func readAvailable() {
        guard !closed else { return }
        let fd = handle.fileDescriptor
        guard fd >= 0 else {
            finishEOF()
            return
        }
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count > 0 {
                storage.append(contentsOf: chunk[0..<count])
            } else if count == 0 {
                finishEOF()
                return
            } else {
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK { return }
                finishEOF()
                return
            }
        }
    }

    private func finishEOF() {
        guard !closed else { return }
        closed = true
        source.cancel()
        if let pending = waiter {
            waiter = nil
            pending.timeout.cancel()
            pending.continuation.resume(returning: storage)
        }
    }

    func finishAndRead(gracePeriod: DispatchTimeInterval = .seconds(2)) async -> Data {
        await withCheckedContinuation { continuation in
            queue.async {
                if !self.closed {
                    self.readAvailable()
                }
                if self.closed {
                    continuation.resume(returning: self.storage)
                    return
                }
                let timeout = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.readAvailable()
                    self.finishEOF()
                }
                self.waiter = (continuation, timeout)
                self.queue.asyncAfter(deadline: .now() + gracePeriod, execute: timeout)
            }
        }
    }

    func cancel() {
        queue.async {
            self.finishEOF()
        }
    }
}

private nonisolated final class ProcessCompletionState: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Int32, any Error>?
    private var result: Result<Int32, any Error>?

    func register(_ continuation: CheckedContinuation<Int32, any Error>) {
        lock.lock()
        if let result {
            lock.unlock()
            continuation.resume(with: result)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func finish(_ result: Result<Int32, any Error>) {
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return
        }
        self.result = result
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

nonisolated enum WebDesignProcess {
    struct Output: Sendable {
        let exitCode: Int32
        let stdout: String
        let stderr: String
        var combinedOutput: String {
            [stdout, stderr].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n")
        }
    }

    private static func terminate(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        let pid = process.processIdentifier
        if pid > 0 {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(250)) {
                if process.isRunning {
                    kill(pid, SIGKILL)
                }
            }
        }
    }

    static func run(
        executable: String,
        arguments: [String],
        cwd: URL,
        environment: [String: String],
        timeout: Duration = .seconds(180),
        eofGracePeriod: DispatchTimeInterval = .seconds(2)
    ) async throws -> Output {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = cwd
        process.environment = environment

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        let state = ProcessCompletionState()
        process.terminationHandler = { proc in
            state.finish(.success(proc.terminationStatus))
        }

        do {
            try process.run()
        } catch {
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            throw error
        }

        // Close parent's write ends so EOF is delivered immediately when the child exits.
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        let stdoutReader = PipeReader(handle: stdoutPipe.fileHandleForReading, label: "rxcode.webdesign.process.stdout")
        let stderrReader = PipeReader(handle: stderrPipe.fileHandleForReading, label: "rxcode.webdesign.process.stderr")

        let timeoutSeconds = max(1.0, Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18)
        let timeoutTask = Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            terminate(process)
            state.finish(.failure(DesignFormatError("Command timed out after \(Int(timeoutSeconds))s.")))
        }

        defer {
            timeoutTask.cancel()
            stdoutReader.cancel()
            stderrReader.cancel()
        }

        let exitCode = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.register(continuation)
            }
        } onCancel: {
            terminate(process)
            state.finish(.failure(CancellationError()))
        }

        async let stdoutData = stdoutReader.finishAndRead(gracePeriod: eofGracePeriod)
        async let stderrData = stderrReader.finishAndRead(gracePeriod: eofGracePeriod)

        return Output(
            exitCode: exitCode,
            stdout: String(decoding: await stdoutData, as: UTF8.self),
            stderr: String(decoding: await stderrData, as: UTF8.self)
        )
    }
}

/// Manages one isolated Next.js preview process bound strictly to loopback (`127.0.0.1:<port>`).
nonisolated final class WebDesignPreviewServer: @unchecked Sendable {
    let port: UInt16
    let workingDirectory: URL
    let baseURL: URL
    private let process: Process
    private let stdoutReadHandle: FileHandle
    private let stderrReadHandle: FileHandle
    private let lock = NSLock()
    private var stopped = false
    private var recentStderr = ""

    private init(
        port: UInt16,
        workingDirectory: URL,
        process: Process,
        stdoutReadHandle: FileHandle,
        stderrReadHandle: FileHandle
    ) {
        self.port = port
        self.workingDirectory = workingDirectory
        self.baseURL = URL(string: "http://127.0.0.1:\(port)")!
        self.process = process
        self.stdoutReadHandle = stdoutReadHandle
        self.stderrReadHandle = stderrReadHandle
    }

    deinit {
        stop(removeWorkingDirectory: true)
    }

    var isRunning: Bool { process.isRunning }

    func url(for routePath: String) -> URL {
        let normalized = WebDesignRoute.normalizePath(routePath)
        return URL(string: "http://127.0.0.1:\(port)\(normalized)") ?? baseURL
    }

    func stop(removeWorkingDirectory: Bool = true) {
        lock.lock()
        let alreadyStopped = stopped
        stopped = true
        lock.unlock()
        if !alreadyStopped {
            stdoutReadHandle.readabilityHandler = nil
            stderrReadHandle.readabilityHandler = nil
            if process.isRunning {
                process.terminate()
                let deadline = Date().addingTimeInterval(1.5)
                while process.isRunning && Date() < deadline {
                    usleep(50_000)
                }
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
            try? stdoutReadHandle.close()
            try? stderrReadHandle.close()
        }
        if removeWorkingDirectory {
            try? FileManager.default.removeItem(at: workingDirectory)
        }
    }

    static func allocateLoopbackPort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw WebDesignBuildError(stage: .serverStart, message: "Could not create loopback socket.")
        }
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            throw WebDesignBuildError(stage: .serverStart, message: "Could not bind loopback port.")
        }

        var assigned = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &assigned) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                getsockname(fd, sockPtr, &length)
            }
        }
        guard nameResult == 0 else {
            throw WebDesignBuildError(stage: .serverStart, message: "Could not inspect assigned loopback port.")
        }
        return UInt16(bigEndian: assigned.sin_port)
    }

    static func start(
        workingDirectory: URL,
        toolchain: WebDesignToolchain.Resolved,
        entryRoute: String
    ) async throws -> WebDesignPreviewServer {
        let port = try allocateLoopbackPort()
        let nextBinary = workingDirectory.appending(path: "node_modules/next/dist/bin/next").path
        guard FileManager.default.fileExists(atPath: nextBinary) else {
            throw WebDesignBuildError(stage: .serverStart, message: "Next.js binary not found in candidate working directory.")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: toolchain.bunPath)
        process.arguments = [nextBinary, "start", "-H", "127.0.0.1", "-p", String(port)]
        process.currentDirectoryURL = workingDirectory

        var env = toolchain.environment
        env["PORT"] = String(port)
        env["HOSTNAME"] = "127.0.0.1"
        env["NODE_ENV"] = "production"
        process.environment = env

        let stderrPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardError = stderrPipe
        process.standardOutput = stdoutPipe
        process.standardInput = FileHandle.nullDevice

        let server = WebDesignPreviewServer(
            port: port,
            workingDirectory: workingDirectory,
            process: process,
            stdoutReadHandle: stdoutPipe.fileHandleForReading,
            stderrReadHandle: stderrPipe.fileHandleForReading
        )
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak server] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let text = String(data: data, encoding: .utf8), let server else { return }
            server.appendStderr(text)
        }
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            }
        }

        do {
            try process.run()
        } catch {
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            try? stderrPipe.fileHandleForReading.close()
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForWriting.close()
            try? stdoutPipe.fileHandleForWriting.close()
            throw WebDesignBuildError(stage: .serverStart, message: "Could not launch Next.js server: \(error.localizedDescription)")
        }

        try? stderrPipe.fileHandleForWriting.close()
        try? stdoutPipe.fileHandleForWriting.close()

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 5
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let probeURL = server.url(for: entryRoute)
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            if Task.isCancelled {
                server.stop(removeWorkingDirectory: true)
                throw CancellationError()
            }
            if !process.isRunning {
                let detail = server.stderrSummary
                server.stop(removeWorkingDirectory: true)
                throw WebDesignBuildError(
                    stage: .serverStart,
                    message: detail.isEmpty ? "Preview server exited with status \(process.terminationStatus)." : detail
                )
            }
            do {
                let (_, response) = try await session.data(from: probeURL)
                if response is HTTPURLResponse {
                    return server
                }
            } catch {
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
        let detail = server.stderrSummary
        server.stop(removeWorkingDirectory: true)
        throw WebDesignBuildError(
            stage: .serverStart,
            message: detail.isEmpty ? "Preview server on 127.0.0.1:\(port) did not respond in time." : detail
        )
    }

    private func appendStderr(_ text: String) {
        lock.lock()
        recentStderr.append(text)
        if recentStderr.count > 4000 {
            recentStderr = String(recentStderr.suffix(4000))
        }
        lock.unlock()
    }

    var stderrSummary: String {
        lock.lock()
        let copy = recentStderr.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.unlock()
        return copy
    }
}
