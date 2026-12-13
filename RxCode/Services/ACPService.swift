import Foundation
import RxCodeCore
import os
actor ACPService {

    let logger = Logger(subsystem: "com.claudework", category: "ACPService")

    struct SessionEntry {
        // Persistent (process-level)
        let process: Process
        // A retry can reuse the thread key before the old process exits.
        let generation = UUID()
        let stdin: FileHandle
        let spec: ACPClientSpec
        let cwd: String
        var canonicalKey: String
        var nextId: Int = 1
        var pending: [Int: CheckedContinuation<JSONValue, Error>] = [:]
        var stderr: String = ""
        var stdoutReaderTask: Task<Void, Never>?
        var stdoutLineCount: Int = 0
        let isEphemeral: Bool
    }
    var sessions: [String: SessionEntry] = [:]
    func killSession(key: String) {
        guard var entry = sessions.removeValue(forKey: key) else { return }
        try? entry.stdin.close()
        if entry.process.isRunning {
            entry.process.terminate()
        }
        entry.stdoutReaderTask?.cancel()
        for (_, cont) in entry.pending {
            cont.resume(throwing: ACPError.streamClosed)
        }
    }
    // MARK: - Process Lifecycle

    func startStderrReader(key: String, generation: UUID, stderr: FileHandle) {
        let chunkStream = AsyncStream<Data> { continuation in
            stderr.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    continuation.finish()
                    handle.readabilityHandler = nil
                } else {
                    continuation.yield(data)
                }
            }
            continuation.onTermination = { _ in
                stderr.readabilityHandler = nil
            }
        }

        Task.detached { [weak self] in
            var buffer = Data()
            for await chunk in chunkStream {
                if Task.isCancelled {
                    stderr.readabilityHandler = nil
                    return
                }
                buffer.append(chunk)
                while let nlIdx = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: buffer.startIndex..<nlIdx)
                    buffer.removeSubrange(buffer.startIndex...nlIdx)
                    guard let line = String(data: lineData, encoding: .utf8) else { continue }
                    await self?.appendProcessStderr(key: key, generation: generation, line: line)
                }
            }
        }
    }

    func appendProcessStderr(key: String, generation: UUID, line: String) {
        let resolved = key
        guard sessions[resolved]?.generation == generation else { return }
        appendStderr(key: resolved, line: line)
    }

    func appendStderr(key: String, line: String) {
        let resolved = key
        mutateSession(resolved) { $0.stderr += line + "\n" }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty {
            logger.info("[ACP][stderr] \(trimmed, privacy: .public)")
        }
    }

    func handleProcessExit(key: String, generation: UUID) {
        let resolved = key
        guard let entry = sessions[resolved], entry.generation == generation else { return }
        logger.info("[ACP] process exit pid=\(entry.process.processIdentifier) status=\(entry.process.terminationStatus) reason=\(String(describing: entry.process.terminationReason.rawValue), privacy: .public) pending=\(entry.pending.count) client=\(entry.spec.displayName, privacy: .public)")
        for (_, cont) in entry.pending {
            cont.resume(throwing: ACPError.processExited(code: entry.process.terminationStatus))
        }
        sessions[resolved]?.pending.removeAll()
    }
}

// MARK: - Errors

enum ACPError: LocalizedError {
    case streamClosed
    case spawnFailed(client: String, directory: String, detail: String)
    case protocolMismatch(String)
    case agentError(code: Int, message: String)
    case processExited(code: Int32)
    case probeTimeout(seconds: Int)
    case authRequired(clientName: String)
    case previousTurnUnconfirmed
    case manualModeUnconfirmed(clientName: String)
    case sessionRestoreFailed(sessionId: String, clientId: String, detail: String)

    /// JSON-RPC error code ACP agents return when a request needs sign-in.
    static let authRequiredCode = -32000

    var errorDescription: String? {
        switch self {
        case .streamClosed: return "ACP stream closed"
        case let .spawnFailed(client, directory, detail): return "Failed to start \(client) in \(directory): \(detail)"
        case .protocolMismatch(let msg): return "ACP protocol mismatch: \(msg)"
        case .agentError(let code, let msg): return "ACP agent error \(code): \(msg)"
        case .processExited(let code): return "ACP agent exited (code \(code))"
        case .probeTimeout(let s): return "ACP agent did not respond within \(s)s"
        case .authRequired(let name): return "\(name) requires sign-in. Open Settings → Agent and choose Manage → Sign In…"
        case .previousTurnUnconfirmed: return "The ACP client hasn’t confirmed that the previous response ended."
        case .manualModeUnconfirmed(let name):
            return "\(name) could not confirm Manual approval mode. Your prompt was held so actions cannot run without approval."
        case let .sessionRestoreFailed(_, _, detail):
            return detail
        }
    }
}
