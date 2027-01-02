import Foundation
import RuntimeProtocol

/// One session per discovery or invocation. Never follow redirects carrying custom credentials.
final class MCPHTTP {
    typealias Object = RuntimeMCP.Object
    private let endpoint: URL
    private let headers: [String: String]
    private let adapter: URL
    private let deadline: Date
    private var stream: MCPStream?
    private var sessionID: String?
    private var version: String?

    init(_ item: RuntimeResource, _ credentials: RuntimeMCPCredentials, adapter: URL, deadline: Date) throws {
        guard var url = URLComponents(string: item.content) else { throw MCPStream.invalid }
        if !credentials.query.isEmpty {
            let items = (url.queryItems ?? []).filter { credentials.query[$0.name] == nil }
            url.queryItems = items + credentials.query.map { URLQueryItem(name: $0.key, value: $0.value) }
            url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let base = url.url else { throw MCPStream.invalid }
        self.adapter = adapter
        self.deadline = deadline
        let reserved = ["accept", "content-type", "mcp-session-id", "mcp-protocol-version"]
        headers = credentials.headers.filter { !reserved.contains($0.key.lowercased()) }
        if item.mcpTransport == .sse {
            var fields = headers
            fields["Accept"] = "text/event-stream"
            let stream = try MCPStream(adapter, base, fields, deadline: deadline)
            do {
                let event = try stream.next(until: deadline)
                guard let location = String(data: event, encoding: .utf8),
                      let post = URL(string: location, relativeTo: base)?.absoluteURL,
                      post.scheme == base.scheme, post.host == base.host, post.port == base.port,
                      post.user == nil, post.password == nil else { throw MCPStream.invalid }
                endpoint = post
                self.stream = stream
            } catch {
                stream.cancel()
                throw error
            }
        } else {
            endpoint = base
        }
    }

    func close() { stream?.cancel() }

    func rpc(_ id: Int?, _ method: String, _ params: Object) throws -> Object {
        var fields = headers
        fields["Content-Type"] = "application/json"
        fields["Accept"] = "application/json, text/event-stream"
        fields["Mcp-Session-Id"] = sessionID
        fields["MCP-Protocol-Version"] = version
        var message: Object = ["jsonrpc": "2.0", "method": method, "params": params]
        message["id"] = id
        let post = try MCPStream(adapter, endpoint, fields, body: JSONSerialization.data(withJSONObject: message),
                                 deadline: deadline)
        defer { post.cancel() }
        guard let id else { return [:] }
        while Date() < deadline {
            let data = try (stream ?? post).next(until: deadline)
            guard let value = try JSONSerialization.jsonObject(with: data) as? Object,
                  value["id"] as? Int == id, value["method"] == nil else { continue }
            if method == "initialize" {
                sessionID = post.response.session.isEmpty ? nil : post.response.session
                version = (value["result"] as? Object)?["protocolVersion"] as? String
            }
            return value
        }
        throw MCPStream.invalid
    }
}

/// Use the packaged service for HTTPS so the standalone Linux worker doesn't link libcurl.
private final class MCPStream {
    static let invalid = RuntimeFailure("Invalid MCP response.")
    struct Response: Decodable {
        let status: Int
        let session: String
        let stream: Bool
    }
    let response: Response
    private let process = Process()
    private let output = Pipe()
    private var buffer = Data()

    init(_ adapter: URL, _ url: URL, _ headers: [String: String], body: Data? = nil, deadline: Date,
         reportStatus: Bool = false, method: String? = nil) throws {
        struct Request: Encodable {
            let url: URL
            let method: String?
            let headers: [String: String]
            let body: Data?
            let timeout: Int
            let reportStatus: Bool
        }
        let input = Pipe()
        process.executableURL = adapter
        process.arguments = ["mcp-http"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        do {
            let request = Request(url: url, method: method, headers: headers, body: body,
                                  timeout: Int(deadline.timeIntervalSinceNow * 1000), reportStatus: reportStatus)
            try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(request))
            try input.fileHandleForWriting.close()
            while !buffer.contains(10) {
                guard buffer.count < 65536,
                      let chunk = ModelProbe.read(output.fileHandleForReading.fileDescriptor, until: deadline) else {
                    throw Self.invalid
                }
                buffer.append(chunk)
            }
            let line = buffer.prefix { $0 != 10 }
            response = try JSONDecoder().decode(Response.self, from: line)
            buffer.removeFirst(line.count + 1)
        } catch {
            try? input.fileHandleForWriting.close()
            Self.stop(process, output)
            throw error
        }
    }

    private static func stop(_ process: Process, _ output: Pipe) {
        try? output.fileHandleForReading.close()
        if process.isRunning { process.terminate() }
        Runtime.release(process)
    }

    func cancel() { Self.stop(process, output) }

    func next(until deadline: Date) throws -> Data {
        if !response.stream {
            if let rest = try output.fileHandleForReading.readToEnd() { buffer.append(rest) }
            guard Runtime.wait(for: process), !buffer.isEmpty, buffer.count <= 4_194_304 else { throw Self.invalid }
            defer { buffer.removeAll() }
            return buffer
        }
        while Date() < deadline {
            while let end = [Data([10, 10]), Data([13, 10, 13, 10])].compactMap({ buffer.range(of: $0) })
                .min(by: { $0.lowerBound < $1.lowerBound }) {
                let lines = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).split(whereSeparator: \.isNewline)
                buffer.removeSubrange(..<end.upperBound)
                let parts = lines.filter { $0.hasPrefix("data:") }.map { $0.dropFirst(5).trimmingCharacters(in: .whitespaces) }
                if !parts.isEmpty { return Data(parts.joined(separator: "\n").utf8) }
            }
            guard let chunk = ModelProbe.read(output.fileHandleForReading.fileDescriptor, until: deadline),
                  buffer.count + chunk.count <= 4_194_304 else { throw Self.invalid }
            buffer.append(chunk)
        }
        throw Self.invalid
    }
}

extension Runtime {
    @concurrent static func requestJSON(_ url: URL, method: String, headers: [String: String], body: Data?,
                                       adapter: URL) async throws -> (Int, Data) {
        let deadline = Date().addingTimeInterval(45)
        let request = try MCPStream(adapter, url, headers, body: body, deadline: deadline, reportStatus: true, method: method)
        defer { request.cancel() }
        let status = request.response.status
        guard status == 200 else { return (status, Data()) }
        guard !request.response.stream else { throw MCPStream.invalid }
        return (status, try request.next(until: deadline))
    }

    func mcpCredentials(for item: RuntimeResource) async throws -> RuntimeMCPCredentials {
        guard let sealed = state.mcpSecrets?[item.id] else {
            guard item.mcpRequiresSignIn != true else { throw RuntimeFailure("Sign in to \(item.name).") }
            return .init()
        }
        var credentials = try identity.credentials(sealed, for: item)
        guard let expiry = credentials.expiresAt, expiry <= Date().addingTimeInterval(30) else { return credentials }
        if let refresh = mcpRefreshes[item.id], refresh.connection == item.mcpConnectionID {
            return try await refresh.task.value
        }
        guard let serviceAdapter else { throw RuntimeFailure("MCP HTTP is unavailable.") }
        let task = Task { [credentials] in
            try await Self.refreshMCP(credentials, item: item, adapter: serviceAdapter)
        }
        mcpRefreshes[item.id] = (item.mcpConnectionID, task)
        defer {
            if mcpRefreshes[item.id]?.connection == item.mcpConnectionID { mcpRefreshes[item.id] = nil }
        }
        credentials = try await task.value
        guard state.mcpSecrets?[item.id] == sealed, state.resources?[item.id] == item else {
            throw RuntimeFailure("MCP settings changed.")
        }
        var next = state
        next.mcpSecrets?[item.id] = try identity.protect(credentials, for: item)
        try commit(next)
        return credentials
    }

    @concurrent private static func refreshMCP(_ saved: RuntimeMCPCredentials, item: RuntimeResource,
                                               adapter: URL) async throws -> RuntimeMCPCredentials {
        let failure = RuntimeFailure("Sign in to this MCP server again.")
        guard let url = saved.tokenEndpoint, let client = saved.clientID, let token = saved.refreshToken else { throw failure }
        var form = URLComponents()
        form.queryItems = ["grant_type": "refresh_token", "refresh_token": token, "client_id": client, "resource": item.content]
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        let body = form.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        let deadline = Date().addingTimeInterval(15)
        let post = try MCPStream(adapter, url, ["Content-Type": "application/x-www-form-urlencoded"],
                                 body: body, deadline: deadline)
        defer { post.cancel() }
        guard post.response.status == 200, !post.response.stream,
              let data = try? post.next(until: deadline),
              let result = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = result["access_token"] as? String, !access.isEmpty else { throw failure }
        var credentials = saved
        credentials.headers["Authorization"] = "Bearer " + access
        credentials.refreshToken = result["refresh_token"] as? String ?? token
        credentials.expiresAt = (result["expires_in"] as? Double).map { Date().addingTimeInterval($0) }
        try credentials.validate(for: item)
        return credentials
    }
}
