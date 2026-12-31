import Foundation
import RxAgentHarness

/// A worker owns one loaded model. No listening socket or token is necessary.
/// Blocking pipe reads and writes run on a dedicated queue, including during model load.
nonisolated final class MLXWorker: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let queue = DispatchQueue(label: "app.rxlab.flowcy.mlx")
    private var buffer = Data()

    var running: Bool { process.isRunning }
    var pid: Int32 { process.processIdentifier }

    static func start(directory: URL) async throws -> MLXWorker {
        let app = try await ComponentStore.shared.install(.mlx)
        let worker = MLXWorker()
        worker.process.executableURL = app.appending(path: "Contents/MacOS/FlowcyMLX")
        worker.process.standardInput = worker.input
        worker.process.standardOutput = worker.output
        worker.process.standardError = FileHandle.nullDevice
        try worker.process.run()
        guard case .ready(1) = try await worker.exchange(nil),
              case .ready(1) = try await worker.exchange(.load(directory: directory)) else {
            throw HarnessModelError.malformed("Unsupported MLX worker protocol.")
        }
        return worker
    }

    deinit { stop() }

    func stop() {
        if process.isRunning { process.terminate() }
    }

    func exchange(_ command: MLXRequest?, onEvent: @escaping @Sendable (MLXReply) -> Void = { _ in }) async throws -> MLXReply {
        try await withTaskCancellationHandler {
            let result: MLXReply = try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    do {
                        if let command {
                            var data = try JSONEncoder().encode(command)
                            data.append(10)
                            try input.fileHandleForWriting.write(contentsOf: data)
                        }
                        while true {
                            let reply = try next()
                            switch reply {
                            case .failure(let message): throw HarnessModelError.unavailable(message)
                            case .overflow(let count): throw HarnessModelError.contextOverflow("The prepared prompt needs compaction (\(count) tokens).")
                            case .text, .tool, .usage, .cache: onEvent(reply)
                            default:
                                continuation.resume(returning: reply)
                                return
                            }
                        }
                    } catch {
                        stop()
                        continuation.resume(throwing: error)
                    }
                }
            }
            try Task.checkCancellation()
            return result
        } onCancel: { self.stop() }
    }

    private func next() throws -> MLXReply {
        while true {
            if let end = buffer.firstIndex(of: 10) {
                let line = Data(buffer[..<end])
                buffer.removeSubrange(...end)
                return try JSONDecoder().decode(MLXReply.self, from: line)
            }
            let chunk = output.fileHandleForReading.availableData
            guard !chunk.isEmpty, buffer.count < 32 * 1024 * 1024 else {
                throw HarnessModelError.unavailable("The MLX worker stopped responding. Try reloading the model.")
            }
            buffer.append(chunk)
        }
    }
}
