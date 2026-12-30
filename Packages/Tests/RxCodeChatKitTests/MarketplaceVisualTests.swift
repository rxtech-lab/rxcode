#if os(macOS)
import AppKit
import RxCodeChatKit
import RxCodeCore
import SwiftUI
import Testing

@MainActor @Suite(.serialized)
struct MarketplaceVisualTests {
    private var target: AnyView {
        AnyView(Menu {
            Picker("Provider", selection: .constant("Codex")) {
                Text("Codex").tag("Codex")
                Text("Claude Code").tag("Claude Code")
            }
        } label: {
            Label("Codex on Build Server", systemImage: "server.rack")
        }.labelStyle(.titleAndIcon).fixedSize())
    }

    @Test func skills() async throws {
        let plugins = [
            ("code-review", "Review a pull request for regressions and suggest tests for risky changes."),
            ("frontend-design", "Design accessible interfaces and build reusable components for web apps."),
            ("gh-fix-ci", "Inspect failing GitHub Actions checks and propose fixes for the current branch."),
            ("pdf", "Read and create PDF files, extract tables and check page layouts."),
            ("playwright", "Test a user journey in the browser and capture screenshots of each step."),
            ("skill-creator", "Turn a repeatable workflow into a skill and test it against sample tasks."),
            ("spreadsheet", "Analyze tables, update formulas and format a workbook for review."),
            ("webapp-testing", "Verify a local web app and collect browser logs when a test fails.")
        ].enumerated().map { index, item in
            let curated = (2...6).contains(index)
            return MarketplacePlugin(
                name: item.0, description: item.1, author: curated ? "OpenAI" : "Anthropic",
                category: curated ? "codex-curated" : "development", homepage: "",
                marketplace: curated ? "openai-skills-curated" : "claude-plugins-official",
                sourceType: .agentSkill, skillPaths: ["skills/\(item.0)"])
        }
        let view = SkillMarketplace(
            isEmbedded: false, plugins: plugins, loading: false,
            isInstalled: { ["code-review", "pdf"].contains($0.name) }, status: { _ in .notInstalled },
            refresh: {}, install: { _ in }, remove: { _ in }, destination: "Codex on Build Server", target: target)
        try await capture(view, name: "mac-skills", size: CGSize(width: 860, height: 720))
    }

    @Test func servers() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MarketplaceFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = MCPMarketplaceClient(baseURL: URL(string: "https://example.test/catalog")!, session: session)
        var selected: String?
        let view = MCPMarketplace(client: client, target: target, action: { entry in
            selected = entry.slug
            return .install()
        }, install: { _ in })
        try await capture(view, name: "mac-mcp", size: CGSize(width: 840, height: 580)) { selected != nil }
        #expect(selected == "docs")
    }

    private func capture(
        _ view: some View, name: String, size: CGSize, ready: () -> Bool = { true }
    ) async throws {
        let host = NSHostingController(rootView: Color.clear.sheet(isPresented: .constant(true)) {
            view.frame(width: size.width, height: size.height)
        })
        let window = NSWindow(contentViewController: host)
        window.setContentSize(CGSize(width: 940, height: 780))
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        for _ in 0..<100 {
            if window.attachedSheet != nil && ready() { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(500))
        let sheet = try #require(window.attachedSheet)
        #expect(sheet.frame.width <= size.width)
        guard let path = ProcessInfo.processInfo.environment["RXCODE_RUNTIME_CAPTURE"] else { return }
        let frame = try #require(sheet.contentView?.superview)
        let bitmap = try #require(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        let image = try #require(bitmap.representation(using: .png, properties: [:]))
        try image.write(to: URL(fileURLWithPath: path).appendingPathComponent("\(name).png"))
    }
}

private final class MarketplaceFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url else { return }
        let json = url.lastPathComponent == "catalog" ? """
        {"items":[
          {"id":"docs","slug":"docs","title":"Library Docs","category":"Developer Tools","publisher":"Docs Team"},
          {"id":"files","slug":"files","title":"Filesystem","category":"Files"},
          {"id":"git","slug":"git","title":"Git","category":"Version Control"},
          {"id":"maps","slug":"maps","title":"Maps","category":"Location Services"},
          {"id":"sqlite","slug":"sqlite","title":"SQLite","category":"Databases"}
        ],"pagination":{}}
        """ : """
        {"item":{"slug":"docs","title":"Library Docs","category":"Developer Tools","publisher":"Docs Team",
          "description":"Search documentation and code examples for the libraries in your project.\\n\\n**Available tools**\\n\\n- Find a library by package name.\\n- Look up an API for a specific version.\\n- Browse examples and migration notes.",
          "homepageUrl":"https://example.test","documentationUrl":"https://example.test/docs",
          "screenshots":[],"transport":"http","config":{"url":"https://example.test/mcp"},"authType":"none","authConfig":{}}}
        """
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
            headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
#endif
