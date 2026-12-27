import RuntimeProtocol
import RxCodeCore
import RxCodeSync
@testable import RxCodeMobile
import ViewInspector
@testable import RxCodeChatKit
import SwiftUI
import XCTest

@MainActor
final class RuntimeVisualTests: XCTestCase {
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

    func testMachines() async throws {
        try await capture("Execution machines", view: Form { Section { ExecutionMachines() } }
            .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline))
    }

    func testPairing() async throws {
        try await capture("Linux pairing", view: RuntimePairing {})
    }

    func testRuntimeName() async throws {
        var machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "ubuntu-01")
        machine.customName = "Home Server"
        let overview = MachineOverview(machine: machine, status: nil, route: nil)
        try await capture("Runtime name", view: overview)
        try await capture("Rename runtime", delay: .milliseconds(1500), view: overview.sheet(isPresented: .constant(true)) {
            RenameRuntimeSheet(machine: machine) { _ in }
        })
    }

    func testAgent() async throws {
        let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Home Server")
        try await capture("Personal agent", view: RuntimeChat(
            machine: machine, agent: .init(id: UUID(), name: "Reviewer", instructions: "Review changes.",
                                         provider: .codex, model: nil),
            workspace: nil, initial: nil))
    }

    private func capture(_ name: String, delay: Duration = .milliseconds(500), view: some View) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: NavigationStack { view })
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: delay)
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
