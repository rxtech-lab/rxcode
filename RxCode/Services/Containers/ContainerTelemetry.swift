import Foundation

nonisolated struct ContainerSample: Decodable, Sendable, Identifiable {
    let id: String
    let cpuUtilization: Double
    let memoryUsageBytes, memoryLimitBytes: Int64
    let networkRxBytes, networkTxBytes, blockReadBytes, blockWriteBytes: Int64
    let numProcesses: Int
    var cpu: String { cpuUtilization.formatted(.percent.precision(.fractionLength(1))) }
}

nonisolated enum ContainerConsole {
    static func exec(_ id: String, shell: String) throws -> [String] {
        guard AppleContainerLifecycle.validIdentifier(id), shell.hasPrefix("/") else {
            throw ContainerServiceError("Choose a valid container and shell path.")
        }
        return ["exec", "--interactive", "--tty", id, shell]
    }

    static func logs(_ id: String, follow: Bool, boot: Bool) throws -> [String] {
        guard AppleContainerLifecycle.validIdentifier(id) else { throw ContainerServiceError("Invalid container ID.") }
        return ["logs", "-n", "500"] + (follow ? ["--follow"] : []) + (boot ? ["--boot"] : []) + [id]
    }

    // Keep just the recent output. Never persist logs or pass them to app diagnostics.
    static func stream(_ arguments: [String]) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: AppleContainerRuntime.executable)
            process.arguments = arguments
            process.standardInput = FileHandle.nullDevice
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            let worker = Task.detached {
                do {
                    try Task.checkCancellation()
                    try process.run()
                    if Task.isCancelled { process.terminate() }
                    var buffer = Data()
                    // A fixed-length read can wait for a full buffer on a quiet live pipe.
                    while !Task.isCancelled {
                        let chunk = pipe.fileHandleForReading.availableData
                        guard !chunk.isEmpty else { break }
                        buffer.append(chunk)
                        if buffer.count > 262144 { buffer = Data(buffer.suffix(262144)) }
                        continuation.yield(buffer)
                    }
                    process.waitUntilExit()
                    guard process.terminationStatus == 0 else {
                        throw ContainerServiceError("Log stream ended. Check the container state and reconnect.")
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in
                worker.cancel()
                if process.isRunning { process.terminate() }
            }
        }
    }
}
