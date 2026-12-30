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

@Test func runtimeCatalogOffersCurrentOpenCodeAndUpdatesLegacyID() {
    let linux = ACPDistribution(binary: ["linux-x86_64": .init(archive: "https://example.org/opencode.tar.gz", cmd: "./opencode")])
    let registry = ACPRegistry(version: "1", agents: [
        .init(id: "opencode-v2", name: "Legacy", version: "2.0.0", description: "", distribution: linux),
        .init(id: "opencode", name: "OpenCode", version: "2.6.7", description: "", icon: "https://example.org/icon.svg", distribution: linux)
    ])
    var catalog = RuntimeCatalog()
    catalog.load(registry, architecture: "x86_64")
    #expect(RuntimeCatalog.npmProviders == [.codex, .claude])
    #expect(catalog.versions[.opencode] == nil)
    #expect(catalog.icon(for: .opencode) == "https://example.org/icon.svg")
    #expect(catalog.icon(for: .acp("opencode-v2")) == catalog.icon(for: .acp("opencode")))
    #expect(catalog.entries.map(\.id) == ["opencode"])
    #expect(catalog.versions[.acp("opencode-v2")] == "2.6.7")
    #expect(catalog.versions[.acp("opencode")] == "2.6.7")
}

#if os(macOS)
import SwiftUI
import AppKit
import ViewInspector

@MainActor @Test func runtimeCatalogSearchOffersOnlyRegistryOpenCode() throws {
    let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")
    let release = ACPRegistryAgent(id: "opencode", name: "OpenCode", version: "2.7.0", description: "",
        distribution: .init(binary: ["linux-aarch64": .init(archive: "https://example.org/arm.tar.gz", cmd: "./opencode")]))
    var catalog = RuntimeCatalog()
    catalog.load(.init(version: "1", agents: [release]), architecture: "arm64")
    let sheet = RuntimeCatalogSheet(machine: machine, catalog: catalog, checking: false, installed: [.opencode],
        retry: {}, install: { _, _ in }, search: "opencod")
    let labels = try sheet.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
    #expect(!labels.contains("Command-line agents"))
    #expect(!labels.contains("opencode-ai"))
    #expect(labels.contains("ACP registry"))
    #expect(labels.contains("v" + release.version))
    #expect(labels.filter { $0 == "Install…" }.count == 1)

    let offline = RuntimeCatalogSheet(machine: machine, catalog: .init(unavailable: true), checking: false,
        installed: [], retry: {}, install: { _, _ in }, search: "opencod")
    let offlineLabels = try offline.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
    #expect(offlineLabels.contains("ACP registry"))
    #expect(!offlineLabels.contains("Install…"))
}

@MainActor @Test(arguments: [RuntimeProvider.codex, .opencode, .acp("opencode")])
func runtimeClientManageMenu(provider: RuntimeProvider) throws {
    let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")
    for managed in [true, false] {
        let client = RuntimeClient(id: provider, name: provider.name, version: nil, path: "/bin/client",
                                   configured: true, canUninstall: managed)
        let view = RuntimeClientsView(machine: machine, clients: [client], architecture: "arm64",
            installing: false, reload: {}, account: { _, _ in }, install: { _, _ in }, uninstall: { _ in })
        let menus = try view.inspect().findAll(ViewType.Menu.self)
        let menu = try #require(menus.first { (try? $0.labelView().text().string()) == "Manage…" })
        let actions = menu.findAll(ViewType.Button.self).compactMap { try? $0.labelView().text().string() }
        let updates = provider == .opencode ? [] : ["Install Latest Version…", "Check for Updates"]
        #expect(actions == updates + ["Sign In Again…", "Add Account…", "Manage Accounts…"] + (managed ? ["Remove…"] : []))
    }
}

@MainActor @Test func runtimeThreadRows() async throws {
    let remote = SessionSidebarRow(title: "Run the Linux test suite", projectName: "RxCode",
        updatedAt: Date().addingTimeInterval(-120), isPinned: true, isRemote: true)
    let local = SessionSidebarRow(title: "Review sidebar spacing", projectName: "RxCode",
        updatedAt: Date().addingTimeInterval(-540))
    #expect(try remote.inspect().findAll(RemoteRuntimeIcon.self).count == 1)
    #expect(try local.inspect().findAll(RemoteRuntimeIcon.self).isEmpty)
    guard let path = ProcessInfo.processInfo.environment["RXCODE_CLIENT_CAPTURE"] else { return }
    let rows = VStack(spacing: 10) {
        remote
        local
    }
    .padding()
    .frame(width: 300)
    .background(ClaudeTheme.sidebarBackground)
    let url = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("threads.png")
    try await captureRuntimeView(rows, to: url)
}

@MainActor private func captureRuntimeView(_ view: some View, to url: URL) async throws {
    let host = NSHostingView(rootView: view.environment(\.appearsActive, true))
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
    window.orderFront(nil)
    defer { window.orderOut(nil) }
    try await Task.sleep(for: .milliseconds(300))
    host.layoutSubtreeIfNeeded()
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    try rep.representation(using: .png, properties: [:])?.write(to: url)
}

@MainActor @Test func runtimeClientCards() async throws {
    let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")
    let account = RuntimeAccount(name: "Work")
    let view = RuntimeClientsView(machine: machine, clients: [
        .init(id: .claude, name: "Claude Code", version: "2.1.358", path: "/home/dev/.local/bin/claude", canUninstall: true),
        .init(id: .codex, name: "Codex", version: "0.180.0", path: "/home/dev/.local/bin/codex",
              accounts: [account], active: account.id, configured: true, canUninstall: true),
        .init(id: .acp("opencode"), name: "OpenCode 2", version: "2.6.6", path: "/home/dev/.local/bin/opencode", canUninstall: true),
        .init(id: .acp("gemini"), name: "Gemini CLI", version: "0.74.1", path: "/home/dev/.local/share/rxcode/clients/gemini", configured: true)
    ], architecture: "arm64", installing: false, reload: {}, account: { _, _ in }, install: { _, _ in }, uninstall: { _ in },
       fetchCatalog: { _ in .init(versions: [.acp("opencode"): "2.6.7"]) })
    let content = view.frame(width: 636, height: 455)
    let host = NSHostingView(rootView: content)
    #expect(host.fittingSize.width <= 636)
    guard let path = ProcessInfo.processInfo.environment["RXCODE_CLIENT_CAPTURE"] else { return }
    let previousTheme = ThemeStore.shared.current
    ThemeStore.shared.current = .claude
    defer { ThemeStore.shared.current = previousTheme }
    // SwiftPM runs without the app's asset catalog.
    let assets = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../../RxCode/Assets.xcassets")
    let artwork = ["ClaudeProvider": "claude", "CodexProvider": "codex"].compactMap { name, file -> NSImage? in
        guard NSImage(named: name) == nil,
              let image = NSImage(contentsOf: assets.appendingPathComponent("\(name).imageset/\(file).svg")) else { return nil }
        image.setName(name)
        return image
    }
    defer { for image in artwork { image.setName(nil) } }
    try await captureRuntimeView(content.background(ClaudeTheme.background).tint(ClaudeTheme.accent),
                                 to: URL(fileURLWithPath: path))
    var transfer = RuntimeInstallation.Progress(.downloading)
    transfer.downloadedBytes = 75_600_000
    transfer.totalBytes = 120_000_000
    transfer.bytesPerSecond = 8_200_000
    for progress in [transfer, .init(.extracting)] {
        let preview = view.frame(width: 640, height: 600).disabled(true)
            .runtimeFeedback(activity: "Installing Google Antigravity", notice: .constant(nil),
                             successes: 0, installation: .init(progress: progress))
            .background(ClaudeTheme.background).tint(ClaudeTheme.accent)
        let url = URL(fileURLWithPath: path).deletingLastPathComponent()
            .appendingPathComponent("mac-\(progress.phase.rawValue).png")
        try await captureRuntimeView(preview, to: url)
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

@MainActor @Test(arguments: [false, true]) func runtimeLoginLocalCallback(hasError: Bool) async throws {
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
    let result = hasError ? "error=access_denied&error_description=private-detail" : "code=private-code"
    let path = "/return?\(result)&state=test"
    let url = try #require(URL(string: "http://127.0.0.1:\(port)" + path))
    // The listener accepts and reads on the main actor, shared with parallel AppKit tests.
    let (data, response) = try await session.data(for: URLRequest(url: url, timeoutInterval: 30))
    let http = try #require(response as? HTTPURLResponse)
    #expect(http.statusCode == 200)
    #expect(http.mimeType == "text/html")
    #expect(http.expectedContentLength == Int64(data.count))
    #expect(http.value(forHTTPHeaderField: "Cache-Control") == "no-store")
    #expect(http.value(forHTTPHeaderField: "Referrer-Policy") == "no-referrer")
    #expect(http.value(forHTTPHeaderField: "Content-Security-Policy")?.contains("default-src 'none'") == true)
    let html = String(decoding: data, as: UTF8.self)
    let title = hasError ? "Sign-in interrupted" : "Continue in RxCode"
    #expect(html.contains("<h1>\(title)</h1>"))
    #expect(html.contains(#"href="rxcode://""#))
    #expect(!html.contains("private-"))
    #expect(!html.contains("state=test"))
    #expect(received == [path])
}
#endif
