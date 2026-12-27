import RuntimeProtocol
import RxCodeCore
import Testing
@testable import RxCodeChatKit

@Test func runtimeCatalogUsesLinuxArchitecture() {
    let entry = ACPRegistryAgent(id: "sample", name: "Sample", version: "1.0.1", description: "",
        distribution: .init(binary: ["linux-aarch64": .init(archive: "https://example.org/a.tar.gz", cmd: "./sample")]))
    #expect(RuntimeCatalog.compatible(entry, architecture: "arm64"))
    #expect(!RuntimeCatalog.compatible(entry, architecture: "x86_64"))
}

#if os(macOS)
import SwiftUI
import AppKit

@MainActor @Test func runtimeClientCards() async throws {
    let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")
    let account = RuntimeAccount(name: "Work")
    let view = RuntimeClientsView(machine: machine, clients: [
        .init(id: .claude, name: "Claude Code", version: "2.1.358", path: "/home/dev/.local/bin/claude"),
        .init(id: .codex, name: "Codex", version: "0.180.0", path: "/home/dev/.local/bin/codex",
              accounts: [account], active: account.id, configured: true),
        .init(id: .opencode, name: "OpenCode", version: "2.6.6", path: "/home/dev/.local/bin/opencode"),
        .init(id: .acp("gemini"), name: "Gemini CLI", version: "0.74.1", path: "/home/dev/.local/share/rxcode/clients/gemini", configured: true)
    ], architecture: "arm64", installing: false, reload: {}, account: { _, _ in }, install: { _, _ in },
       fetchCatalog: { _ in .init(versions: [.opencode: "2.6.7"]) })
    let host = NSHostingView(rootView: view.frame(width: 685, height: 455).background(.background))
    host.frame = NSRect(x: 0, y: 0, width: 685, height: 455)
    try await Task.sleep(for: .milliseconds(100))
    host.layoutSubtreeIfNeeded()
    #expect(host.fittingSize.width <= 685)
    if let path = ProcessInfo.processInfo.environment["RXCODE_CLIENT_CAPTURE"] {
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
@MainActor @Test(arguments: ["browser", "login", "antigravity"]) func runtimeSignInSheet(flow: String) async throws {
    let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")
    let provider: RuntimeProvider = flow == "antigravity" ? .acp("antigravity-acp") : .codex
    let client = RuntimeClient(id: provider, name: provider.name, version: nil, path: "/home/dev/.local/bin/client")
    let view = RuntimeSignIn(machine: machine, client: client) { _, _ in
        var prompt = RuntimeLoginPrompt()
        prompt.interactive = true
        if flow == "antigravity" {
            prompt.browserURL = URL(string: "https://accounts.google.com/o/oauth2/auth?state=test&redirect_uri=http%3A%2F%2Flocalhost%3A45527%2Fauth%2Fcallback")
        } else if flow == "browser" {
            prompt.browserURL = URL(string: "https://auth.openai.com/oauth/authorize?state=test&redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback")
        } else {
            prompt.output = "Open https://example.org/device and enter the code below.\n\nTEST-1234"
        }
        return prompt
    }
    let host = NSHostingView(rootView: view.frame(width: 620, height: 520).background(.background))
    host.frame = NSRect(x: 0, y: 0, width: 620, height: 520)
    try await Task.sleep(for: .milliseconds(120))
    host.layoutSubtreeIfNeeded()
    #expect(host.fittingSize.width <= 620)
    if let path = ProcessInfo.processInfo.environment["RXCODE_CLIENT_CAPTURE"] {
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let url = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent(flow + ".png")
        try rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}

@MainActor @Test func runtimeLoginLocalCallback() async throws {
    let listener = RuntimeLoginListener()
    defer { listener.stop() }
    var received: [String] = []
    var listeningPort: Int?
    for _ in 0..<5 {
        let port = Int.random(in: 49152...65535)
        let authorization = try #require(URL(string: "https://example.org/auth?state=test&redirect_uri=http://localhost:\(port)/return"))
        let redirect = try #require(LoginRedirect(authorization: authorization))
        var ready: Bool?
        listener.start(redirect, ready: { ready = true },
                       receive: { received.append($0) }, failed: { ready = false })
        for _ in 0..<100 where ready == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        if ready == true {
            listeningPort = port
            break
        }
    }
    let port = try #require(listeningPort)
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let path = "/return?code=abc&state=test"
    let url = try #require(URL(string: "http://127.0.0.1:\(port)" + path))
    let (_, response) = try await session.data(for: URLRequest(url: url, timeoutInterval: 3))
    #expect((response as? HTTPURLResponse)?.statusCode == 200)
    #expect(received == [path])
}
#endif
