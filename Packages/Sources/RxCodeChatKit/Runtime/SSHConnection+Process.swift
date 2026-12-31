#if os(macOS)
    import Darwin
    import Foundation
    import RuntimeProtocol

    /// Keeps the exit status and bounded SSH diagnostics so failures can explain why an operation stopped.
    nonisolated struct SSHCommandFailure: LocalizedError {
        let status: Int32
        let stderr: String

        init(status: Int32, stderr: String = "") {
            self.status = status
            self.stderr = stderr
        }

        var errorDescription: String? {
            let lower = stderr.lowercased()
            if lower.contains("no space left on device") {
                return "The server ran out of disk space while deploying the runtime."
            }
            if lower.contains("control socket connect") || lower.contains("mux_client")
                || lower.contains("controlpath")
            {
                return "The SSH session closed before the operation finished. Sign in again and retry."
            }
            if lower.contains("broken pipe") || lower.contains("connection reset")
                || lower.contains("connection closed") || lower.contains("connection timed out")
                || status == 255
            {
                return "The SSH connection was lost before the operation finished. Check the network and try again."
            }
            if lower.contains("permission denied") || lower.contains("authentication failed") {
                return "SSH authentication failed or the server denied permission."
            }
            if lower.contains("failed to connect to bus")
                || lower.contains("system has not been booted with systemd")
            {
                return "Couldn’t reach the user systemd service on the server."
            }
            if lower.contains("not managed by this installer") {
                return "The existing rxcode command on the server isn’t managed by this installer."
            }
            return "SSH operation failed (exit \(status)). Check the host key, authentication and user service."
        }
    }

    private nonisolated final class SSHProcessState: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var cancelSignalled = false
        private var lastActivity = ProcessInfo.processInfo.systemUptime
        private var uploadFinished: Bool
        private var stage: SSHInstallProgress?

        init(hasInput: Bool) {
            uploadFinished = !hasInput
        }

        var isCancelled: Bool {
            lock.withLock { cancelled }
        }

        func touch() {
            lock.withLock { lastActivity = ProcessInfo.processInfo.systemUptime }
        }

        func markUploadFinished() {
            lock.withLock {
                uploadFinished = true
                lastActivity = ProcessInfo.processInfo.systemUptime
            }
        }

        func setStage(_ newStage: SSHInstallProgress) {
            lock.withLock {
                stage = newStage
                lastActivity = ProcessInfo.processInfo.systemUptime
            }
        }

        func idleSnapshot() -> (elapsed: TimeInterval, uploadFinished: Bool, stage: SSHInstallProgress?) {
            lock.withLock {
                (ProcessInfo.processInfo.systemUptime - lastActivity, uploadFinished, stage)
            }
        }

        func cancel(process: Process, cancelWriter: FileHandle) {
            let shouldSignal = lock.withLock { () -> Bool in
                cancelled = true
                guard !cancelSignalled else { return false }
                cancelSignalled = true
                return true
            }
            if shouldSignal {
                try? cancelWriter.write(contentsOf: Data([1]))
                try? cancelWriter.close()
            }
            if process.isRunning {
                process.terminate()
            }
        }

        func finishCancelWriter(_ cancelWriter: FileHandle) {
            let shouldClose = lock.withLock { () -> Bool in
                guard !cancelSignalled else { return false }
                cancelSignalled = true
                return true
            }
            if shouldClose {
                try? cancelWriter.close()
            }
        }
    }

    nonisolated extension SSHConnection {
        static func runProcess(
            executable: URL,
            arguments: [String],
            input: Data? = nil,
            idleTimeout: TimeInterval? = nil,
            progress: @escaping @Sendable (SSHInstallProgress) -> Void = { _ in }
        ) async throws -> String {
            try Task.checkCancellation()
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            let uploadPipe = Pipe()
            let cancelPipe = Pipe()
            // The server may close its end while the archive is still being written.
            if input != nil, fcntl(uploadPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            process.standardInput = uploadPipe
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe
            let state = SSHProcessState(hasInput: input != nil)

            return try await withTaskCancellationHandler {
                try await Task.detached {
                    defer { state.finishCancelWriter(cancelPipe.fileHandleForWriting) }
                    if state.isCancelled { throw CancellationError() }
                    try process.run()
                    if state.isCancelled {
                        Self.terminateProcess(process)
                        throw CancellationError()
                    }
                    // Never interpret remote text as a command or display it as setup guidance.
                    if let input {
                        DispatchQueue.global(qos: .userInitiated).async {
                            defer {
                                try? uploadPipe.fileHandleForWriting.close()
                                state.markUploadFinished()
                            }
                            try? Self.writeArchive(
                                input,
                                to: uploadPipe.fileHandleForWriting,
                                isCancelled: { state.isCancelled },
                                onActivity: { state.touch() },
                                progress: progress
                            )
                        }
                    } else {
                        try? uploadPipe.fileHandleForWriting.close()
                    }

                    let stdoutFd = stdoutPipe.fileHandleForReading.fileDescriptor
                    let stderrFd = stderrPipe.fileHandleForReading.fileDescriptor
                    let cancelFd = cancelPipe.fileHandleForReading.fileDescriptor
                    Self.setNonBlocking(stdoutFd)
                    Self.setNonBlocking(stderrFd)

                    var stdoutOpen = true
                    var stderrOpen = true
                    var output = Data()
                    var stderrData = Data()
                    var reader = SSHInstallProgressReader()
                    var buffer = [UInt8](repeating: 0, count: 4096)

                    while stdoutOpen || stderrOpen {
                        if state.isCancelled {
                            Self.terminateProcess(process)
                            throw CancellationError()
                        }
                        if let idleTimeout {
                            let snapshot = state.idleSnapshot()
                            if snapshot.elapsed >= idleTimeout {
                                Self.terminateProcess(process)
                                throw Self.timeoutFailure(
                                    hasInput: input != nil,
                                    uploadFinished: snapshot.uploadFinished,
                                    stage: snapshot.stage
                                )
                            }
                        }

                        var fds = [
                            pollfd(fd: stdoutOpen ? stdoutFd : -1, events: Int16(POLLIN), revents: 0),
                            pollfd(fd: stderrOpen ? stderrFd : -1, events: Int16(POLLIN), revents: 0),
                            pollfd(fd: cancelFd, events: Int16(POLLIN), revents: 0),
                        ]
                        let ready = Darwin.poll(&fds, nfds_t(fds.count), 250)
                        if ready < 0 {
                            if errno == EINTR { continue }
                            Self.terminateProcess(process)
                            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                        }
                        if ready == 0 { continue }

                        if fds[2].revents & Int16(POLLIN | POLLHUP | POLLERR) != 0 {
                            Self.terminateProcess(process)
                            throw CancellationError()
                        }

                        if stdoutOpen, fds[0].revents & Int16(POLLIN | POLLHUP | POLLERR) != 0 {
                            while true {
                                let count = Darwin.read(stdoutFd, &buffer, buffer.count)
                                if count > 0 {
                                    guard output.count + count < 16_384 else {
                                        Self.terminateProcess(process)
                                        throw RuntimeFailure("Unexpected SSH response")
                                    }
                                    output.append(contentsOf: buffer[0..<count])
                                    state.touch()
                                    if input != nil {
                                        reader.read(output) { phase in
                                            state.setStage(phase)
                                            progress(phase)
                                        }
                                    }
                                } else if count == 0 {
                                    stdoutOpen = false
                                    break
                                } else if errno == EINTR {
                                    continue
                                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                                    break
                                } else {
                                    stdoutOpen = false
                                    break
                                }
                            }
                        }

                        if stderrOpen, fds[1].revents & Int16(POLLIN | POLLHUP | POLLERR) != 0 {
                            while true {
                                let count = Darwin.read(stderrFd, &buffer, buffer.count)
                                if count > 0 {
                                    let remaining = max(0, 4096 - stderrData.count)
                                    if remaining > 0 {
                                        stderrData.append(contentsOf: buffer[0..<min(count, remaining)])
                                    }
                                } else if count == 0 {
                                    stderrOpen = false
                                    break
                                } else if errno == EINTR {
                                    continue
                                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                                    break
                                } else {
                                    stderrOpen = false
                                    break
                                }
                            }
                        }
                    }

                    if state.isCancelled {
                        Self.terminateProcess(process)
                        throw CancellationError()
                    }
                    let exitDeadline = ProcessInfo.processInfo.systemUptime + 5
                    while process.isRunning {
                        if state.isCancelled {
                            Self.terminateProcess(process)
                            throw CancellationError()
                        }
                        if ProcessInfo.processInfo.systemUptime >= exitDeadline {
                            Self.terminateProcess(process)
                            break
                        }
                        usleep(10_000)
                    }
                    process.waitUntilExit()
                    if state.isCancelled { throw CancellationError() }
                    guard process.terminationStatus == 0 else {
                        throw SSHCommandFailure(
                            status: process.terminationStatus,
                            stderr: String(decoding: stderrData, as: UTF8.self)
                        )
                    }
                    return String(decoding: output, as: UTF8.self).trimmingCharacters(
                        in: .whitespacesAndNewlines)
                }.value
            } onCancel: {
                state.cancel(process: process, cancelWriter: cancelPipe.fileHandleForWriting)
            }
        }

        private static func setNonBlocking(_ fd: Int32) {
            let flags = fcntl(fd, F_GETFL)
            if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        }

        private static func terminateProcess(_ process: Process) {
            guard process.isRunning else { return }
            process.terminate()
            let deadline = ProcessInfo.processInfo.systemUptime + 0.3
            while process.isRunning, ProcessInfo.processInfo.systemUptime < deadline {
                usleep(10_000)
            }
            if process.isRunning {
                Darwin.kill(process.processIdentifier, SIGKILL)
            }
        }

        private static func timeoutFailure(
            hasInput: Bool, uploadFinished: Bool, stage: SSHInstallProgress?
        ) -> RuntimeFailure {
            guard hasInput else {
                return RuntimeFailure("The SSH command timed out. Check the network connection and try again.")
            }
            if !uploadFinished {
                return RuntimeFailure("The upload to the server stalled. Check the network connection and try again.")
            }
            switch stage {
            case nil:
                return RuntimeFailure(
                    "The server stopped responding while finishing the upload. Check the connection and disk space, then try again."
                )
            case .uploading:
                return RuntimeFailure("The upload to the server stalled. Check the network connection and try again.")
            case .unpacking:
                return RuntimeFailure("The server stopped responding while verifying and unpacking the runtime.")
            case .installing:
                return RuntimeFailure("The server stopped responding while installing the runtime service.")
            case .starting:
                return RuntimeFailure("The server stopped responding while starting the runtime service.")
            }
        }

        static func writeArchive(
            _ data: Data, to handle: FileHandle,
            isCancelled: () -> Bool = { false },
            onActivity: () -> Void = {},
            progress: (SSHInstallProgress) -> Void
        ) throws {
            progress(.uploading(sent: 0, total: data.count))
            let fd = handle.fileDescriptor
            var start = data.startIndex
            while start < data.endIndex {
                if isCancelled() { throw CancellationError() }
                let end = min(start + 512 * 1024, data.endIndex)
                let slice = data[start..<end]
                try slice.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var written = 0
                    while written < raw.count {
                        if isCancelled() { throw CancellationError() }
                        let count = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                        if count > 0 {
                            written += count
                            onActivity()
                        } else if count < 0, errno == EINTR {
                            continue
                        } else {
                            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                        }
                    }
                }
                progress(.uploading(sent: end - data.startIndex, total: data.count))
                start = end
            }
        }
    }
#endif
