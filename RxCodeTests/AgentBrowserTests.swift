import Network
import RxCodeCore
import RxCodeSync
import SwiftUI
import WebKit
import XCTest
@testable import RxCode

/// A local page with a scrolling panel, a stable button and a changing region.
/// Neither engine needs a network account or a browser profile from the user.
private nonisolated final class BrowserFixture: @unchecked Sendable {
    private let listener: NWListener
    static let html = """
    <!doctype html><title>Project activity</title>
    <style>
    body { background:#f4f6fc; margin:4%; font:18px system-ui; color:#183256 }
    input,button { border-radius:8px; height:44px; width:180px; border:1px solid #ced4e6; font:16px system-ui; padding:0 12px }
    button { background:#3355cb; color:white; width:130px }
    #panel { width:90%; overflow:auto; height:176px; background:white; border-radius:16px; padding:16px }
    #panel div { height:150px; border-bottom:1px solid #dae0ee }
    </style>
    <h1>Project activity</h1><input id="draft" aria-label="Task"><button id="apply"
      onclick="document.getElementById('status').textContent=document.getElementById('draft').value">Apply</button>
    <p id="status">Ready</p>
    <section id="panel"><div>Drafts</div><div>In review</div><div>Completed</div></section>
    <p id="clock">Latest update</p><div style="height:1200px"></div>
    <script>setInterval(()=>clock.textContent="Updated "+Date.now(),150)</script>
    """
    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { _, _, _, _ in
                let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nConnection: close\r\nContent-Length: \(Self.html.utf8.count)\r\n\r\n" + Self.html
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .global())
    }

    func address() async throws -> String {
        for _ in 0..<100 {
            if let port = listener.port, port != .any {
                return "http://127.0.0.1:\(port.rawValue)/"
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw URLError(.timedOut)
    }

    func stop() { listener.cancel() }
}

@MainActor
final class AgentBrowserTests: XCTestCase {
    func testProviderPreflightAndDiscoveryOnStartAndResume() async throws {
        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        await app.ideMCPServer.setHandler(app)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = Project(name: "Browser tests", path: root.path)
        app.projects = [project]
        let tools = Set(IDEToolRegistry.browserTools.map(\.name))
        XCTAssertTrue(tools.contains("ide__browser_scroll"))
        XCTAssertTrue(tools.allSatisfy { AgentToolRoles.denial(of: $0, role: .mainAgent) == nil })
        for provider: AgentProvider in [.claudeCode, .codex, .acp, .localAgent] {
            let key = UUID().uuidString
            app.updateState(key) { $0.agentProvider = provider }
            for resume in [false, true] {
                let flight = await app.resolveStreamPreflight(
                    streamId: UUID(), prompt: "Browse", cwd: root.path, cliSessionId: resume ? key : nil, sessionKey: key,
                    agentProvider: provider, model: nil, effort: nil, permissionMode: .default, registerMode: .default,
                    projectId: project.id, includeIDEMCP: true, includePriorContext: false, streamStart: Date()
                )
                let prompt = (flight.extraSystemPrompt ?? "") + flight.resolvedPrompt
                XCTAssertTrue(prompt.contains("ide__browser_open"), "\(provider) resume \(resume)")
                XCTAssertTrue(prompt.contains("permission before opening an external browser"))
                if provider == .localAgent {
                    let local = try XCTUnwrap(flight.inProcessTools)
                    XCTAssertTrue(tools.isSubset(of: local.tools.map(\.name)))
                    let tabs = try await local.call("ide__browser_tabs", .object([:]))
                    XCTAssertEqual(tabs, .array([]))
                } else {
                    let bridge = try XCTUnwrap(flight.ideBridgeCommand)
                    switch provider {
                    case .acp: XCTAssertFalse(flight.acpMCPServers.isEmpty)
                    case .claudeCode: XCTAssertNotNil(flight.mcpClaudeConfigPath)
                    case .codex: XCTAssertTrue(flight.mcpCodexOverrides.contains { $0.contains("rxcode-ide") })
                    default: break
                    }
                    let connection = MCPAppConnection(detail: .init(name: "rxcode-ide", scope: .user, transport: .stdio,
                                                                  url: nil, command: bridge.command, args: bridge.args, env: [:]))
                    let names = try await connection.nativeToolDescriptors().compactMap { $0["name"]?.stringValue }
                    XCTAssertTrue(tools.isSubset(of: names))
                }
            }
            await app.ideMCPServer.release(sessionKey: key)
        }
    }

    func testTakeOverAndCloseInvalidateQueuedWorkAndReshareDoesNotReviveIt() async throws {
        let app = AppState(startBackgroundServices: false)
        let browser = WorkspaceBrowser(engineOverride: .webkit)
        let other = app.agentBrowsers.open(for: "other", engine: .webkit)
        defer { other.end() }
        for close in [false, true] {
            let tab = browser.addTab()
            let grant = try XCTUnwrap(app.agentBrowsers.share(tab, with: "main"))
            let hold = AsyncStream<Void>.makeStream()
            let started = expectation(description: "First operation holds grant")
            let first = Task {
                try await grant.perform {
                    started.fulfill()
                    for await _ in hold.stream { break }
                    return .string("dispatched")
                }
            }
            await fulfillment(of: [started], timeout: 2)
            let queued = Task {
                try await grant.perform {
                    XCTFail("The canceled click reached dispatch")
                    return .null
                }
            }
            try await Task.sleep(for: .milliseconds(15))
            if close { browser.close(tab.id) } else { grant.end() }
            XCTAssertThrowsError(try grant.permit.dispatch { XCTFail("Revoked socket enqueue") })
            XCTAssertNil(app.agentBrowsers["main"])
            if !close {
                XCTAssertFalse(tab.isClosed)
                XCTAssertNotNil(app.agentBrowsers.share(tab, with: "main"))
            }
            hold.continuation.finish()
            let result = try await first.value
            XCTAssertEqual(result, .string("dispatched"))
            do { _ = try await queued.value; XCTFail("Queued action was allowed") } catch {}
            try other.validate()
            app.agentBrowsers.end("main")
        }
    }

    func testWindowlessWebKit() async throws { try await exercise(.webkit) }

    func testWindowlessChrome() async throws {
        guard BrowserEngineManager.shared.isChromeAvailable else { throw XCTSkip("Chrome unavailable") }
        try await exercise(.chrome)
    }

    private func exercise(_ engine: BrowserEngineKind) async throws {
        let site = try BrowserFixture()
        defer { site.stop() }
        let url = try await site.address()
        let app = AppState(startBackgroundServices: false)
        let session = app.agentBrowsers.open(for: "pending", engine: engine)
        defer { session.end() }
        let tab = session.tab
        let other = app.agentBrowsers.open(for: "other", engine: engine)
        defer { other.end() }
        XCTAssertNotEqual(tab.id, other.tab.id)
        app.agentBrowsers.redirect(from: "pending", to: "current")
        app.sessionIdRedirect["pending"] = "current"
        let selected = NSApp.keyWindow
        let responder = selected?.firstResponder
        func call(_ tool: String, _ fields: [String: JSONValue] = [:]) async throws -> JSONValue {
            var args = fields
            if tool != "open" { args["tab_id"] = .string(tab.id.uuidString) }
            return try await app.ideHandleToolCall(name: "ide__browser_" + tool, arguments: .object(args), sessionKey: "pending")
        }
        let opened = try await call("open", ["url": .string(url)])
        XCTAssertEqual(opened["tab_id"], .string(tab.id.uuidString))
        let elements = try await call("inspect")
        XCTAssertTrue(elements.arrayValue?.contains { $0["selector"] == .string("#panel") } == true)
        XCTAssertNil(tab.webView.window)
        do {
            _ = try await app.handleDesignTool("ide__browser_inspect", arguments: ["tab_id": .string(tab.id.uuidString)], sessionKey: "other")
            XCTFail("Cross-thread access")
        } catch {}
        if engine == .webkit { tab.webView.pageZoom = 1.25 }
        let unique = String(UUID().uuidString.prefix(8))
        _ = try await call("type", ["selector":"#draft", "text":.string(unique)])
        let frames = app.browserFrames(for: "current")
        var received: [BrowserFrame] = []
        let viewer = Task {
            for await frame in frames { received.append(frame) }
        }
        defer { viewer.cancel() }
        _ = try await call("click", ["selector":"#apply"])
        let clicked = try XCTUnwrap(session.feed.markedFrame)
        XCTAssertEqual(clicked.marker?.kind, .click)
        XCTAssertEqual(clicked.sessionID, session.id)
        let state = try await tab.inspectPage("pick", point: .init(x: 0.2, y: engine == .webkit ? 0.28 : 0.22))
        if engine == .webkit {
            let result = try await tab.webView.evaluateJavaScript("document.getElementById('status').textContent")
            XCTAssertEqual(result as? String, unique)
        } else {
            let result = try await tab.chromeController?.evaluateIsolatedScript(body: "return document.getElementById('status').textContent", arguments: [:])
            XCTAssertEqual(result, unique)
        }
        XCTAssertNotNil(state["tag"])
        let scroll = try await call("scroll", ["selector":"#panel","delta_y":155])
        XCTAssertEqual(scroll["deltaY"], .number(155))
        let moved = try XCTUnwrap(session.feed.markedFrame)
        XCTAssertEqual(moved.marker?.kind, .scrollDown)
        XCTAssertGreaterThan(moved.frameNumber, clicked.frameNumber)
        XCTAssertEqual(moved.pageRevision, clicked.pageRevision)
        XCTAssertNotEqual(moved.image, clicked.image)
        let shot = try await call("screenshot")
        XCTAssertEqual(shot["content"]?.arrayValue?.first?["type"], "image")
        // Repeated background captures used to stall after the fourth snapshot.
        // Count only fresh frames after the action and the explicit still.
        let last = received.last?.frameNumber ?? moved.frameNumber
        let minimum = engine == .webkit ? 6 : 2
        func freshFrames() -> [BrowserFrame] { received.filter { $0.frameNumber > last && $0.marker == nil } }
        for _ in 0..<100 where freshFrames().count < minimum {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertGreaterThanOrEqual(freshFrames().count, minimum)
        XCTAssertGreaterThan(Set(freshFrames().map(\.image)).count, 1)
        XCTAssertTrue(NSApp.keyWindow === selected)
        XCTAssertTrue(selected?.firstResponder === responder)
        let page = try await call("scroll", ["delta_y":120])
        XCTAssertEqual(page["deltaY"], .number(120))
        do {
            _ = try await call("click", ["selector":"#missing"])
            XCTFail("Missing target accepted")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Inspect")) }
        _ = try await call("navigate", ["action":"reload"])
        _ = try await call("inspect")
        XCTAssertGreaterThan(session.revision, moved.pageRevision)
        XCTAssertNil(session.feed.markedFrame)
        viewer.cancel()
        for _ in 0..<30 where session.feed.hasViewers { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertFalse(session.feed.hasViewers)
        if engine == .webkit { try await Task.sleep(for: .seconds(2)) }
        let idleShot = try await call("screenshot")
        XCTAssertEqual(idleShot["content"]?.arrayValue?.first?["type"], "image")
        XCTAssertFalse(session.feed.hasViewers)
    }
}
