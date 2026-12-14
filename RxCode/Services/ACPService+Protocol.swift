import Foundation
import RxCodeCore
import os

// MARK: - JSON-RPC Framing, Read Loop & Agent Messages

extension ACPService {

    // MARK: - JSON-RPC Framing

    func sendRequest(key: String, method: String, params: [String: JSONValue], requestId: Int? = nil)
        async throws -> JSONValue
    {
        try Task.checkCancellation()
        guard sessions[key] != nil else { throw ACPError.streamClosed }

        let id = requestId ?? nextRequestId(key: key)
        let frame: [String: JSONValue] = [
            "jsonrpc": .string("2.0"),
            "id": .number(Double(id)),
            "method": .string(method),
            "params": .object(params)
        ]
        try writeFrame(key: key, frame: .object(frame))
        logger.info("[ACP] → \(method, privacy: .public) id=\(id) key=\(key, privacy: .public)")

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                mutateSession(key) { $0.pending[id] = cont }
            }
        } onCancel: {
            Task { await self.cancelPendingProbeRequest(key: key, id: id) }
        }
    }

    private func cancelPendingProbeRequest(key: String, id: Int) {
        guard sessions[key]?.isEphemeral == true else { return }
        let pending = sessions[key]?.pending.removeValue(forKey: id)
        pending?.resume(throwing: CancellationError())
    }

    func sendResult(key: String, id: JSONValue, result: JSONValue) {
        let frame: [String: JSONValue] = [
            "jsonrpc": .string("2.0"),
            "id": id,
            "result": result
        ]
        try? writeFrame(key: key, frame: .object(frame))
    }

    func sendError(key: String, id: JSONValue, code: Int, message: String) {
        let frame: [String: JSONValue] = [
            "jsonrpc": .string("2.0"),
            "id": id,
            "error": .object([
                "code": .number(Double(code)),
                "message": .string(message)
            ])
        ]
        try? writeFrame(key: key, frame: .object(frame))
    }

    func writeFrame(key: String, frame: JSONValue) throws {
        guard let entry = sessions[key] else { throw ACPError.streamClosed }
        let data = try JSONEncoder().encode(frame)
        var line = data
        line.append(0x0A)
        try entry.stdin.write(contentsOf: line)
    }

    func nextRequestId(key: String) -> Int {
        var id = 0
        mutateSession(key) { entry in
            id = entry.nextId
            entry.nextId += 1
        }
        return id
    }

    func mutateSession(_ key: String, _ mutate: (inout SessionEntry) -> Void) {
        guard var entry = sessions[key] else { return }
        mutate(&entry)
        sessions[key] = entry
    }

    // MARK: - Read Loop
    //
    // We deliberately avoid `FileHandle.bytes.lines`: in practice that
    // AsyncSequence does not reliably drain Pipe-backed stdout on Darwin —
    // bytes can sit indefinitely until the writer closes the pipe. Instead we
    // use `readabilityHandler`, which is GCD-backed and fires as soon as data
    // arrives, and split into newline-delimited frames ourselves.

    static func spawnStdoutReader(
        key: String,
        generation: UUID,
        stdout: FileHandle,
        service: ACPService
    ) -> Task<Void, Never> {
        let chunkStream = AsyncStream<Data> { continuation in
            stdout.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    continuation.finish()
                    handle.readabilityHandler = nil
                } else {
                    continuation.yield(data)
                }
            }
            continuation.onTermination = { _ in
                stdout.readabilityHandler = nil
            }
        }

        return Task.detached { [weak service] in
            await service?.logReaderStarted(key: key)
            var buffer = Data()
            for await chunk in chunkStream {
                if Task.isCancelled {
                    await service?.logReaderCancelled(key: key)
                    stdout.readabilityHandler = nil
                    return
                }
                buffer.append(chunk)
                while let nlIdx = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: buffer.startIndex..<nlIdx)
                    buffer.removeSubrange(buffer.startIndex...nlIdx)
                    guard !lineData.isEmpty,
                          let line = String(data: lineData, encoding: .utf8) else { continue }
                    await service?.deliverStdoutLine(key: key, generation: generation, line: line, data: lineData)
                }
            }
            await service?.logReaderEOF(key: key)
        }
    }

    func logReaderStarted(key: String) {
        logger.info("[ACP] read loop started for key=\(key, privacy: .public)")
    }
    func logReaderCancelled(key: String) {
        logger.info("[ACP] read loop cancelled for key=\(key, privacy: .public)")
    }
    func logReaderEOF(key: String) {
        logger.info("[ACP] read loop EOF for key=\(key, privacy: .public)")
    }
    func logReaderError(error: Error) {
        logger.warning("[ACP] read loop error: \(error.localizedDescription, privacy: .public)")
    }

    func deliverStdoutLine(key: String, generation: UUID, line: String, data: Data) async {
        // Resolve the latest canonical key in case the entry has been
        // re-keyed (bootstrap key → agent sessionId).
        let resolved = key
        guard sessions[resolved]?.generation == generation else { return }
        var lineCount = 0
        mutateSession(resolved) { entry in
            entry.stdoutLineCount += 1
            lineCount = entry.stdoutLineCount
        }
        if lineCount == 1 {
            let pid = sessions[resolved]?.process.processIdentifier ?? 0
            logger.info("[ACP] first stdout line key=\(resolved, privacy: .public) pid=\(pid) line=\(line.prefix(240), privacy: .public)")
        }
        logger.info("[ACP][stdout] \(line.prefix(400), privacy: .public)")
        await handleIncoming(key: resolved, data: data)
    }

    func handleIncoming(key: String, data: Data) async {
        let value: JSONValue
        do {
            value = try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            logger.warning("[ACP] decode failed: \(String(data: data, encoding: .utf8) ?? "<binary>", privacy: .public)")
            return
        }
        guard let obj = value.objectValue else { return }

        // Response (has "id" and "result"/"error", no "method").
        if obj["method"] == nil, let idVal = obj["id"], let idInt = idVal.intValue {
            resolveResponse(key: key, id: idInt, body: obj)
            return
        }

        // Request or notification (has "method").
        if let id = obj["id"] {
            sendError(key: key, id: id, code: -32601, message: "Unavailable during discovery")
        }
    }

    func resolveResponse(key: String, id: Int, body: [String: JSONValue]) {
        var cont: CheckedContinuation<JSONValue, Error>?
        mutateSession(key) { entry in
            cont = entry.pending.removeValue(forKey: id)
        }
        guard let cont else {
            logger.warning("[ACP] ← response id=\(id) had no pending continuation key=\(key, privacy: .public)")
            return
        }
        if let err = body["error"]?.objectValue {
            let summary = err["message"]?.stringValue ?? "ACP error"
            let detail = err["data"]?.objectValue?["message"]?.stringValue
            let msg = detail.map { $0 == summary ? summary : "\(summary): \($0)" } ?? summary
            let code = err["code"]?.intValue ?? -1
            logger.error("[ACP] ← error id=\(id) code=\(code) msg=\(msg, privacy: .public)")
            cont.resume(throwing: ACPError.agentError(code: code, message: msg))
        } else {
            let result = body["result"] ?? .null
            logger.info("[ACP] ← ok id=\(id) result=\(result.shortDescription, privacy: .public)")
            cont.resume(returning: result)
        }
    }
}
