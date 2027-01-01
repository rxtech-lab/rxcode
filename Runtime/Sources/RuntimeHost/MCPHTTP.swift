import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import RuntimeProtocol

/// One session per discovery or invocation. Never follow redirects carrying custom credentials.
final class MCPHTTP {
    typealias Object = RuntimeMCP.Object
    private let endpoint: URL
    private let headers: [String: String]
    private let deadline: Date
    private var stream: MCPStream?
    private var sessionID: String?
    private var version: String?

    init(_ item: RuntimeResource, _ credentials: RuntimeMCPCredentials, deadline: Date) throws {
        guard var url = URLComponents(string: item.content) else { throw MCPStream.invalid }
        if !credentials.query.isEmpty {
            let items = (url.queryItems ?? []).filter { credentials.query[$0.name] == nil }
            url.queryItems = items + credentials.query.map { URLQueryItem(name: $0.key, value: $0.value) }
            url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let base = url.url else { throw MCPStream.invalid }
        self.deadline = deadline
        headers = credentials.headers
        if item.mcpTransport == .sse {
            let stream = MCPStream()
            var request = URLRequest(url: base)
            request.allHTTPHeaderFields = headers
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            stream.start(request)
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
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.allHTTPHeaderFields = headers
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version")
        var message: Object = ["jsonrpc": "2.0", "method": method, "params": params]
        message["id"] = id
        request.httpBody = try JSONSerialization.data(withJSONObject: message)
        let post = MCPStream()
        post.start(request)
        defer { post.cancel() }
        if stream != nil || id == nil { _ = try post.next(until: deadline, headersOnly: true) }
        guard let id else { return [:] }
        while Date() < deadline {
            let data = try (stream ?? post).next(until: deadline)
            guard let value = try JSONSerialization.jsonObject(with: data) as? Object,
                  value["id"] as? Int == id, value["method"] == nil else { continue }
            if method == "initialize" {
                sessionID = post.responseHeader("Mcp-Session-Id")
                version = (value["result"] as? Object)?["protocolVersion"] as? String
            }
            return value
        }
        throw MCPStream.invalid
    }
}

/// Linux FoundationNetworking has no URLSession.bytes. Consume a complete SSE event as soon as
/// it arrives, including when the server leaves the connection open indefinitely.
private final class MCPStream: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let invalid = RuntimeFailure("Invalid MCP response.")
    private let lock = NSCondition()
    private var response: HTTPURLResponse?
    private var buffer = Data()
    private var finished = false
    private var failed = false
    private var session: URLSession?

    func start(_ request: URLRequest) {
        // Linux dispatches data callbacks to the session delegate, even if a task delegate is set.
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        self.session = session
        session.dataTask(with: request).resume()
    }

    func cancel() { session?.invalidateAndCancel() }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        self.response = response as? HTTPURLResponse
        failed = !(200..<300).contains(self.response?.statusCode ?? 0)
        lock.signal()
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        if buffer.count + data.count > 4_194_304 { failed = true } else { buffer.append(data) }
        lock.signal()
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        finished = true
        failed = failed || error != nil
        lock.signal()
        lock.unlock()
    }

    func responseHeader(_ key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return response?.value(forHTTPHeaderField: key)
    }

    func next(until deadline: Date, headersOnly: Bool = false) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        while !failed && Date() < deadline {
            if headersOnly, response != nil { return Data() }
            if response?.mimeType == "text/event-stream" {
                while let end = [Data([10, 10]), Data([13, 10, 13, 10])].compactMap({ buffer.range(of: $0) })
                    .min(by: { $0.lowerBound < $1.lowerBound }) {
                    let lines = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).split(whereSeparator: \.isNewline)
                    buffer.removeSubrange(..<end.upperBound)
                    let parts = lines.filter { $0.hasPrefix("data:") }.map { $0.dropFirst(5).trimmingCharacters(in: .whitespaces) }
                    if !parts.isEmpty { return Data(parts.joined(separator: "\n").utf8) }
                }
            } else if finished && !buffer.isEmpty {
                defer { buffer.removeAll() }
                return buffer
            }
            if finished || !lock.wait(until: deadline) { break }
        }
        throw Self.invalid
    }
}

extension Runtime {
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
        let task = Task { [credentials] in
            try await Self.refreshMCP(credentials, item: item)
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

    private static func refreshMCP(_ saved: RuntimeMCPCredentials, item: RuntimeResource) async throws -> RuntimeMCPCredentials {
        let failure = RuntimeFailure("Sign in to this MCP server again.")
        guard let url = saved.tokenEndpoint, let client = saved.clientID, let token = saved.refreshToken else { throw failure }
        let session = URLSession(configuration: .ephemeral, delegate: MCPStream(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var form = URLComponents()
        form.queryItems = ["grant_type": "refresh_token", "refresh_token": token, "client_id": client, "resource": item.content]
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        request.httpBody = form.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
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
