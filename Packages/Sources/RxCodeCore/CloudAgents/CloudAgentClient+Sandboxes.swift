import Foundation

private let sandboxPath = ["api", "v1", "sandboxes"]

extension CloudAgentClient {
    public func sandboxes(filter: SandboxFilter = .all, cursor: String? = nil) async throws -> SandboxPage {
        var query = [URLQueryItem(name: "status", value: filter.rawValue), URLQueryItem(name: "pageSize", value: "25")]
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        return try await request(sandboxPath, cloudPath: false, query: query, as: SandboxPage.self)
    }

    public func sandbox(id: String) async throws -> SandboxDetail {
        try await request(sandboxPath + [id], cloudPath: false, as: SandboxDetail.self)
    }

    public func terminateSandbox(id: String, reason: String) async throws -> SandboxSession {
        struct Response: Decodable { let session: SandboxSession }
        return try await request(sandboxPath + [id, "terminate"], cloudPath: false, method: "POST",
                                 body: ["reason": .string(reason)], as: Response.self).session
    }

    /// Awaits each event handler so cancellation and backpressure follow the consumer's task.
    public func streamSandboxLogs(
        id: String,
        afterSeq: Int,
        receive: @Sendable (SandboxLogEvent) async -> Void
    ) async throws {
        var request = try makeRequest(sandboxPath + [id, "logs", "stream"], cloudPath: false,
                                      query: [URLQueryItem(name: "afterSeq", value: String(afterSeq))])
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let initial = try await openSandboxStream(request, refresh: false)
        let (bytes, response): (URLSession.AsyncBytes, URLResponse)
        if (initial.1 as? HTTPURLResponse)?.statusCode == 401 {
            initial.0.task.cancel()
            (bytes, response) = try await openSandboxStream(request, refresh: true)
        } else {
            (bytes, response) = initial
        }
        defer { bytes.task.cancel() }
        try Self.validate(response, operation: "Sandbox log stream")
        guard response.mimeType == "text/event-stream" else { throw CloudAgentClientError.invalidResponse }

        var parser = SandboxSSEParser()
        var line = [UInt8]()
        var previousWasCR = false
        for try await byte in bytes {
            if byte == 10 && previousWasCR {
                previousWasCR = false
                continue
            }
            previousWasCR = byte == 13
            guard byte == 10 || byte == 13 else {
                line.append(byte)
                continue
            }
            let event = try parser.consume(String(decoding: line, as: UTF8.self))
            line.removeAll(keepingCapacity: true)
            if let event {
                try Task.checkCancellation()
                await receive(event)
                if case .done = event { return }
            }
        }
    }

    private func openSandboxStream(
        _ request: URLRequest, refresh: Bool
    ) async throws -> (URLSession.AsyncBytes, URLResponse) {
        let authorized = try await authorizedRequest(request, refresh: refresh)
        return try await session.bytes(for: authorized)
    }
}

struct SandboxSSEParser {
    private var name = ""
    private var data: [String] = []

    mutating func consume(_ line: String) throws -> SandboxLogEvent? {
        if line.isEmpty {
            defer {
                name = ""
                data.removeAll(keepingCapacity: true)
            }
            guard !data.isEmpty else { return nil }
            let payload = Data(data.joined(separator: "\n").utf8)
            let decoder = JSONDecoder()
            switch name {
            case "log": return try .log(decoder.decode(SandboxLog.self, from: payload))
            case "status": return try .status(decoder.decode(SandboxStatusUpdate.self, from: payload))
            case "done":
                struct Done: Decodable { let status: String }
                return try .done(decoder.decode(Done.self, from: payload).status)
            default: return nil
            }
        }
        let fields = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let value = fields.count == 2 ? fields[1] : ""
        let content = String(value.first == " " ? value.dropFirst() : value)
        switch fields.first {
        case "event": name = content
        case "data": data.append(content)
        default: break
        }
        return nil
    }
}
