import Foundation
import Synchronization
import Testing
@testable import RxCodeCore

@Suite("Flowcy sandboxes")
struct FlowcySandboxTests {
    @Test func decodesNullableMetadataAndUnknownProviderValues() throws {
        let detail = try JSONDecoder().decode(SandboxDetail.self, from: Data(SandboxFixtureProtocol.detail.utf8))
        #expect(detail.session.id == "sandbox-1")
        #expect(detail.session.isActive)
        #expect(detail.session.agentName == nil)
        #expect(detail.session.estimatedCostUsd == 0.001)
        #expect(detail.session.metadata?["nested"] == .object(["ready": .bool(true)]))
        #expect(detail.logs.first?.id == "log-1")
        #expect(detail.logs.first?.stream == "system")
        #expect(detail.outputFiles.first?.downloadPath == "/api/v1/agent/cloud/attachments/file-1/download")

        let changed = SandboxFixtureProtocol.session.replacingOccurrences(of: "\"opensandbox\"", with: "\"future-provider\"")
            .replacingOccurrences(of: "\"running\"", with: "\"future-status\"")
        let future = try JSONDecoder().decode(SandboxSession.self, from: Data(changed.utf8))
        #expect(future.provider == "future-provider")
        #expect(future.status == "future-status")
        #expect(!future.isActive)
    }

    @Test func parsesMultilineSSEAndIgnoresHeartbeatsAndUnknownEvents() throws {
        var parser = SandboxSSEParser()
        let lines = [
            ": ping", "", "event: log", "id: 2", #"data: {"seq":2,"stream":"stderr","#,
            #"data: "text":"héllo\nworld","createdAt":null}"#, "",
            "event: future", "data: arbitrary", "",
            "event: status", #"data: {"status":"succeeded","exitCode":0,"durationMs":123,"error":null}"#, "",
            "event: done", #"data: {"status":"succeeded"}"#, "",
        ]
        let events = try lines.compactMap { try parser.consume($0) }
        #expect(events.count == 3)
        guard case .log(let log) = events.first, case .status(let update) = events.dropFirst().first,
              case .done(let status) = events.last else {
            Issue.record("Expected log, status, and done events in order.")
            return
        }
        #expect(log.seq == 2)
        #expect(log.text == "héllo\nworld")
        #expect(update.exitCode == 0)
        #expect(update.durationMs == 123)
        #expect(status == "succeeded")
    }

    @Test func sendsAuthenticatedListDetailTerminateAndDownloadRequests() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let api = CloudAgentClient(baseURL: URL(string: "https://sandbox-rest.test")!, session: session) {
            $0 ? "fresh" : "stale"
        }
        let cursor = "2026-12-14T12:00:00.123+08:00"
        let page = try await api.sandboxes(filter: .failed, cursor: cursor)
        #expect(page.summary.active == 1)
        #expect(page.summary.scaleToZeroEnabled == true)
        #expect(page.pagination.nextCursor == "2026-12-12T00:00:00.000Z")
        #expect(try await api.sandbox(id: "sandbox-1").outputFiles.first?.filename == "report.pdf")
        let terminated = try await api.terminateSandbox(id: "sandbox-1", reason: "Terminated from RxCode Desktop")
        #expect(terminated.status == "terminated")
        #expect(!terminated.isActive)
        #expect(try await api.attachmentDownloadURL(id: "file-1").host == "storage.example")
    }

    @Test func resumesSSEAfterSequenceAndRefreshesUnauthorizedToken() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let api = CloudAgentClient(baseURL: URL(string: "https://sandbox-stream.test")!, session: session) {
            $0 ? "fresh" : "stale"
        }
        let events = Mutex<[String]>([])
        try await api.streamSandboxLogs(id: "sandbox-1", afterSeq: 7) { event in
            events.withLock {
                switch event {
                case .log(let log): $0.append("\(log.seq):\(log.stream):\(log.text)")
                case .status(let state): $0.append(state.status)
                case .done(let status): $0.append("done:\(status)")
                }
            }
        }
        #expect(events.withLock { $0 } == ["8:stdout:ready", "succeeded", "done:succeeded"])
    }

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SandboxFixtureProtocol.self]
        return URLSession(configuration: config)
    }
}

private final class SandboxFixtureProtocol: URLProtocol, @unchecked Sendable {
    static let session = """
        {"id":"sandbox-1","provider":"opensandbox","status":"running","source":"manual","runtime":"node",
        "command":"echo hello","createdAt":"2026-12-14T12:00:00.123Z","agentName":null,"estimatedCostUsd":0.001,
        "metadata":{"nested":{"ready":true}},"extra":"ignored"}
        """
    static let detail = """
        {"session":\(session),"logs":[{"id":"log-1","seq":1,"stream":"system","text":"Started","createdAt":null}],
        "outputFiles":[{"id":"file-1","filename":"report.pdf","sizeBytes":123,"status":"uploaded",
        "downloadPath":"/api/v1/agent/cloud/attachments/file-1/download"}]}
        """

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let bearer = request.value(forHTTPHeaderField: "Authorization")
        if bearer == "Bearer stale" {
            respond(status: 401, body: "{}")
            return
        }
        guard bearer == "Bearer fresh" else { respond(status: 403, body: "{}"); return }
        switch (request.httpMethod, url.path) {
        case ("GET", "/api/v1/sandboxes") where url.absoluteString.contains("%2B08:00") && Set(query) == [
            URLQueryItem(name: "status", value: "failed"),
            URLQueryItem(name: "pageSize", value: "25"),
            URLQueryItem(name: "cursor", value: "2026-12-14T12:00:00.123+08:00"),
        ]:
            respond(body: """
                {"items":[\(Self.session)],"pagination":{"nextCursor":"2026-12-12T00:00:00.000Z","hasMore":true},
                "summary":{"total":2,"active":1,"succeeded":0,"failed":1,"terminated":0,
                "activeProvider":"opensandbox","openSandboxConfigured":true,"scaleToZeroEnabled":true}}
                """)
        case ("GET", "/api/v1/sandboxes/sandbox-1"):
            respond(body: Self.detail)
        case ("GET", "/api/v1/agent/cloud/attachments/file-1/download"):
            respond(body: #"{"url":"https://storage.example/signed"}"#)
        case ("POST", "/api/v1/sandboxes/sandbox-1/terminate"):
            let body = request.httpBody ?? request.httpBodyStream.map { stream in
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 1024)
                while true {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { return data }
                    data.append(contentsOf: buffer.prefix(count))
                }
            } ?? Data()
            guard request.value(forHTTPHeaderField: "Content-Type") == "application/json",
                  (try? JSONDecoder().decode([String: String].self, from: body)) == ["reason": "Terminated from RxCode Desktop"]
            else { respond(status: 400, body: #"{"error":"Unexpected termination body"}"#); return }
            let updated = Self.session.replacingOccurrences(of: "\"running\"", with: "\"terminated\"")
            respond(body: """
                {"session":\(updated)}
                """)
        case ("GET", "/api/v1/sandboxes/sandbox-1/logs/stream")
            where query == [URLQueryItem(name: "afterSeq", value: "7")] &&
                request.value(forHTTPHeaderField: "Accept") == "text/event-stream":
            respond(type: "text/event-stream; charset=utf-8", body: [
                ": ping", "", "event: log", #"data: {"seq":8,"stream":"stdout","text":"ready"}"#, "",
                "event: status", #"data: {"status":"succeeded","exitCode":0}"#, "",
                "event: done", #"data: {"status":"succeeded"}"#, "", "",
            ].joined(separator: "\r\n"))
        default:
            respond(status: 404, body: #"{"error":"Unexpected sandbox request"}"#)
        }
    }

    private func respond(status: Int = 200, type: String = "application/json", body: String) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": type])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
