import RxCodeChatKit
import RxCodeCore
import SwiftUI
import XCTest

@MainActor
final class MarketplaceVisualTests: XCTestCase {
    private var target: AnyView {
        AnyView(Menu {
            Picker("Provider", selection: .constant("Codex")) {
                Text("Codex").tag("Codex")
                Text("Claude Code").tag("Claude Code")
            }
        } label: {
            Label("Codex", systemImage: "server.rack")
        }.labelStyle(.titleAndIcon).fixedSize())
    }

    func testSkills() async throws {
        let plugins = [
            ("code-review", "Review a pull request for regressions and suggest tests for risky changes."),
            ("frontend-design", "Design accessible interfaces and build reusable components for web apps."),
            ("gh-fix-ci", "Inspect failing GitHub Actions checks and propose fixes for the current branch."),
            ("pdf", "Read and create PDF files, extract tables and check page layouts."),
            ("playwright", "Test a user journey in the browser and capture screenshots of each step."),
            ("skill-creator", "Turn a repeatable workflow into a skill and test it against sample tasks.")
        ].enumerated().map { index, item in
            let curated = index >= 2
            return MarketplacePlugin(
                name: item.0, description: item.1, author: curated ? "OpenAI" : "Anthropic",
                category: curated ? "codex-curated" : "development", homepage: "",
                marketplace: curated ? "openai-skills-curated" : "claude-plugins-official",
                sourceType: .agentSkill, skillPaths: ["skills/\(item.0)"])
        }
        try await capture("iPhone skills", SkillMarketplace(
            isEmbedded: false, plugins: plugins, loading: false,
            isInstalled: { ["code-review", "pdf"].contains($0.name) }, status: { _ in .notInstalled },
            refresh: {}, install: { _ in }, remove: { _ in }, destination: "Codex on Build Server", target: target))
    }

    func testServers() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MarketplaceFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = MCPMarketplaceClient(baseURL: URL(string: "https://example.test/catalog")!, session: session)
        try await capture("iPhone MCP", MCPMarketplace(
            client: client, target: target, action: { _ in .install() }, install: { _ in }))
    }

    private func capture(_ name: String, _ view: some View) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Color(uiColor: .systemBackground)
            .sheet(isPresented: .constant(true)) { view })
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(850))
        XCTAssertNotNil(window.rootViewController?.presentedViewController)
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

private final class MarketplaceFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url else { return }
        let json = """
        {"items":[
          {"id":"docs","slug":"docs","title":"Library Docs","category":"Developer Tools","publisher":"Docs Team"},
          {"id":"files","slug":"files","title":"Filesystem","category":"Files"},
          {"id":"git","slug":"git","title":"Git","category":"Version Control"},
          {"id":"maps","slug":"maps","title":"Maps","category":"Location Services"},
          {"id":"sqlite","slug":"sqlite","title":"SQLite","category":"Databases"},
          {"id":"time","slug":"time","title":"Time","category":"Productivity"},
          {"id":"browser","slug":"browser","title":"Web Browser","category":"Developer Tools"}
        ],"pagination":{}}
        """
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
            headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
