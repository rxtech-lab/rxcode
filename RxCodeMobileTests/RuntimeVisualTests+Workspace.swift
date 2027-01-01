import RuntimeProtocol
import RxAgentManagement
import RxCodeCore
import RxCodeSync
@testable import RxCodeMobile
import ViewInspector
@testable import RxCodeChatKit
import SwiftUI
import XCTest

extension RuntimeVisualTests {
    func testRuntimeFilePreview() async throws {
        let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")
        let workspace = RuntimeWorkspace(id: UUID(), path: "/srv/project", branch: "main", revision: nil, dirty: false)
        let directory = RuntimeDirectory()
        directory.updateStatus(.init(name: machine.name, system: "Linux", architecture: "arm64", version: "test",
            cores: 8, memory: 0, uptime: 0, availableDisk: nil, active: 0, pending: 0, installed: [],
            permissions: [.status, .projects, .modify], lingers: nil), on: machine, route: "Direct")
        let reference = try XCTUnwrap(RuntimeFileReference(
            machineID: machine.id, workspace: workspace, link: .init(path: "Release notes.md")))
        let bytes = Data("""
        # Release notes

        The build is ready for review. Check [the test results](reports/tests.md) before publishing.

        ## Changes

        - Restored recent conversations after reconnecting.
        - Added read-only previews for files in this project.
        - Preserved the original filename on download.

        ## Verification

        ```sh
        swift test --package-path Runtime
        ```
        """.utf8)
        var opened = false
        let preview = RuntimeFilePreview(reference: reference, machine: machine, directory: directory) { command in
            guard case .read(workspace.id, reference.path) = command else { throw RuntimeFailure("Unexpected operation") }
            opened = true
            var reply = RuntimeReply()
            reply.data = bytes
            reply.revision = bytes.runtimeDigest
            return reply
        }
        try await capture("Runtime file preview", delay: .seconds(1), view:
            Color.clear.sheet(isPresented: .constant(true)) { preview })
        XCTAssertTrue(opened)
    }

    func testRemoteThreadIcon() async throws {
        let project = UUID()
        func card(_ provider: AgentProvider, _ title: String) -> MobileThreadCard {
            let session = SessionSummary(id: provider.rawValue, projectId: project, title: title, updatedAt: Date(),
                isPinned: false, isArchived: false, chatModel: .init(provider: provider, model: "default"))
            return MobileThreadCard(session: session, isSelected: false)
        }
        let remote = card(.remote, "Run the Linux test suite")
        let local = card(.codex, "Review sidebar spacing")
        XCTAssertEqual(try remote.inspect().findAll(RemoteRuntimeIcon.self).count, 1)
        XCTAssertTrue(try local.inspect().findAll(RemoteRuntimeIcon.self).isEmpty)
        try await capture("Remote thread icon", view: VStack {
            remote
            local
            Spacer()
        }.padding().navigationTitle("Threads"))
    }

    func testRemoteClientManagement() async throws {
        let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")
        let view = RuntimeClientsView(machine: machine, clients: [
            .init(id: .acp("antigravity-acp"), name: "Google Antigravity", version: "1.6.2",
                  path: "/home/dev/.local/share/rxcode/clients/antigravity", configured: true, canUninstall: true),
            .init(id: .acp("opencode"), name: "OpenCode 2", version: "2.6.7",
                  path: "/home/dev/.local/share/rxcode/clients/opencode", canUninstall: true)
        ], architecture: "arm64", installing: false, reload: {}, account: { _, _ in }, install: { _, _ in },
           uninstall: { _ in }, fetchCatalog: { _ in RuntimeCatalog() })
        try await capture("Remote client management", view: view)
        var transfer = RuntimeInstallation.Progress(.downloading)
        transfer.downloadedBytes = 75_600_000
        transfer.totalBytes = 120_000_000
        transfer.bytesPerSecond = 8_200_000
        try await capture("Remote install progress", view: view.disabled(true)
            .runtimeFeedback(activity: "Installing Google Antigravity", notice: .constant(nil), successes: 0,
                             installation: .init(progress: transfer)).tint(ClaudeTheme.accent))
    }

    func testRuntimeMCPConnectionSheet() async throws {
        let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")
        let server = RuntimeResource(name: "Docs", kind: .mcp, provider: .codex,
            content: "https://example.org/mcp", mcpTransport: .http)
        let sheet = RuntimeMCPConnection(machine: machine, setup: .init(item: server, existing: true)) { _ in
            XCTFail("Preview must not connect.")
        }
        try await capture("iPhone MCP sign in", delay: .seconds(1),
            view: Color.clear.sheet(isPresented: .constant(true)) { sheet },
            verify: { window in XCTAssertNotNil(window.rootViewController?.presentedViewController) })
    }

    func testRemoteInstallCatalog() async throws {
        let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")
        let release = ACPRegistryAgent(id: "opencode", name: "OpenCode", version: "2.7.0", description: "",
            distribution: .init(binary: ["linux-aarch64": .init(archive: "https://example.org/arm.tar.gz", cmd: "./opencode")]))
        var catalog = RuntimeCatalog(versions: [.codex: "0.180.0", .claude: "2.1.358"])
        catalog.load(.init(version: "1", agents: [release]), architecture: "arm64")
        let sheet = RuntimeCatalogSheet(machine: machine, catalog: catalog, checking: false, installed: [.codex],
            retry: {}, install: { _, _ in })
        XCTAssertEqual(RuntimeCatalog.npmProviders + catalog.entries.map { .acp($0.id) },
                       [.codex, .claude, .acp("opencode")])
        try await capture("Remote install catalog", delay: .seconds(1),
            view: Color.clear.sheet(isPresented: .constant(true)) { sheet },
            verify: { window in XCTAssertNotNil(window.rootViewController?.presentedViewController) })
    }

    func testSignInTerminal() async throws {
        let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")
        let client = RuntimeClient(id: .opencode, name: "OpenCode (ACP)", version: nil, path: "opencode")
        let view = RuntimeSignIn(machine: machine, client: client) { _, _ in
            var prompt = RuntimeLoginPrompt()
            prompt.interactive = true
            prompt.output = [
                "┌  Add credential", "│", "◆  Select provider", "│", "│  Search: ",
                "│  ● OpenCode (recommended)", "│  ○ OpenAI", "│  ○ GitHub Copilot",
                "│  ○ Google", "│  ○ Anthropic", "│  ○ OpenRouter", "│  ○ Vercel AI Gateway",
                "│  …", "│  ↑/↓ to select • Enter: confirm • Type: to search", "└", "\u{1b}[5;12H"
            ].joined(separator: "\r\n")
            return prompt
        }
        try await capture("Sign-in terminal", delay: .seconds(1), view: view)
    }

    func testRuntimeLiveBrowser() async throws {
        let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: agentHost.name)
        let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .codex, model: nil)
        let contact = RemoteAgentContact(machine: machine, agent: agent, status: agentHost, isConnected: true)
        XCTAssertTrue(contact.supportsLiveBrowser)
        XCTAssertFalse(RemoteAgentContact(machine: machine, agent: agent, status: agentHost, isConnected: false).supportsLiveBrowser)
        try await capture("Runtime Live Browser", view: Color.clear.sheet(isPresented: .constant(true)) {
            NavigationStack {
                MobileRuntimeLiveBrowser(contact: contact, runID: nil)
                    .environment(\.scenePhase, .active)
            }
        })

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        func image(_ width: CGFloat) -> UIImage {
            UIGraphicsImageRenderer(size: CGSize(width: width, height: 10), format: format).image { context in
                UIColor.blue.setFill()
                context.fill(CGRect(x: 0, y: 0, width: width, height: 10))
            }
        }
        let jpeg = try XCTUnwrap(image(20).jpegData(compressionQuality: 0.8))
        let decoded = try await MobileRuntimeLiveBrowser.decode(jpeg)
        XCTAssertEqual(decoded.size.width, 20)
        for invalid in [try XCTUnwrap(image(2049).jpegData(compressionQuality: 0.8)), try XCTUnwrap(image(20).pngData())] {
            do {
                _ = try await MobileRuntimeLiveBrowser.decode(invalid)
                XCTFail("Unexpected browser frame")
            } catch let error as URLError {
                XCTAssertEqual(error.code, .cannotDecodeContentData)
            }
        }
    }

    func testRemoteBrowserLogin() async throws {
        let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")
        let client = RuntimeClient(id: .acp("gemini"), name: "Gemini CLI", version: nil, path: "/usr/bin/gemini")
        try await capture("Gemini sign-in", view: RuntimeSignIn(machine: machine, client: client) { _, _ in
            var prompt = RuntimeLoginPrompt()
            prompt.browserURL = URL(string: "https://accounts.google.com/o/oauth2/auth?state=test&redirect_uri=http%3A%2F%2F127.0.0.1%3A52890%2Foauth2callback")
            return prompt
        })
    }

    func testRemoteAntigravityLogin() async throws {
        let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")
        let provider = RuntimeProvider.acp("antigravity-acp")
        let client = RuntimeClient(id: provider, name: provider.name, version: nil, path: "/clients/antigravity")
        try await capture("Antigravity sign-in", view: RuntimeSignIn(machine: machine, client: client) { _, _ in
            var prompt = RuntimeLoginPrompt()
            prompt.interactive = true
            prompt.browserURL = URL(string: "https://accounts.google.com/o/oauth2/auth?state=test&redirect_uri=http%3A%2F%2Flocalhost%3A45527%2Fauth%2Fcallback")
            return prompt
        })
    }
}
