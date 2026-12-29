import RuntimeProtocol
import RxAgentManagement
import RxCodeCore
import RxCodeSync
@testable import RxCodeMobile
import ViewInspector
@testable import RxCodeChatKit
import SwiftUI
import XCTest

@MainActor
final class RuntimeVisualTests: XCTestCase {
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

    func testMachines() async throws {
        let state = MobileAppState()
        let mac = PairedDesktop(pubkeyHex: "mac", displayName: "Studio Mac", pairedAt: .now, lastSeen: nil)
        state.pairedDesktops = [mac]
        state.pairedDesktopPubkey = mac.pubkeyHex
        let host = RemoteAgents.Machine(id: "fixture", name: "Build Server", isConnected: true)
        try await capture("Paired runtimes", delay: .seconds(1), view: Color.clear.sheet(isPresented: .constant(true)) {
            MobilePairedComputersView(onSelect: { _ in }, onPair: {}, runtimes: { [host] })
                .environmentObject(state)
        })
    }

    func testPairing() async throws {
        let state = MobileAppState()
        try await capture("Pair runtime", view: OnboardingView(showsCancelButton: true).environmentObject(state))
        let token = RuntimeInvitation(runtime: RuntimeIdentity().id, direct: nil, relay: URL(string: "wss://relay.example/ws"))
        let url = try XCTUnwrap(URL(string: token.link()))
        XCTAssertEqual(url.host, PairingToken.deeplinkHost)
        XCTAssertEqual(url.path, PairingToken.deeplinkPath)
        XCTAssertNil(url.query)
        XCTAssertNotNil(RuntimePairingLink(url))
        XCTAssertThrowsError(try PairingToken.parse(url.absoluteString))
        try await capture("Runtime invitation", delay: .seconds(1), view:
            OnboardingView(showsCancelButton: true, pairingURL: .constant(url)).environmentObject(state))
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

    func testRuntimeDeviceAccess() async throws {
        let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")
        let local = String(repeating: "bc670a29f8145da2", count: 4)
        let peer = String(repeating: "1d2c9ae807ab3625", count: 4)
        let page = RuntimeAccessContent(machine: machine, local: local,
            devices: [local: Set(RuntimePermission.allCases), peer: RuntimePermission.invited])
        try await capture("Device Access", view: Color.clear.navigationTitle("Runtime")
            .navigationDestination(isPresented: .constant(true)) {
                page.navigationTitle("Device Access").tint(ClaudeTheme.accent)
            })
    }

    private var agentHost: RuntimeStatus {
        runtimeStatus(permissions: Set(RuntimePermission.allCases))
    }

    private func runtimeStatus(permissions: Set<RuntimePermission>) -> RuntimeStatus {
        RuntimeStatus(name: "Build Server", system: "Linux", architecture: "arm64", version: "0.1.8",
            cores: 4, memory: 0, uptime: 0, availableDisk: nil, active: 0, pending: 0,
            installed: [.codex, .claude, .acp("gemini")], permissions: permissions,
            lingers: true, models: [
                .init(provider: .codex, models: [.init(id: "gpt-5.4", name: "GPT-5.4")]),
                .init(provider: .claude, models: [.init(id: "sonnet", name: "Sonnet")]),
                .init(provider: .acp("gemini"), models: [.init(id: "gemini-pro", name: "Gemini Pro")])
            ], capabilities: Set(RuntimeCapability.allCases))
    }

    private func reviewer(on host: RuntimeStatus, connected: Bool = true) -> RemoteAgentContact {
        let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: host.name)
        var agent = RuntimeAgent(id: UUID(), name: "Reviewer", instructions: "Review changes.",
                                 provider: .codex, model: "gpt-5.4")
        agent.petLookId = MobilePetPreset.cat.rawValue
        agent.memory = "Check both iPhone and iPad layouts."
        return RemoteAgentContact(machine: machine, agent: agent, status: host, isConnected: connected)
    }

    func testChatBodyFitsDeviceStackBudget() {
        // Debug builds make many temporary copies of the chat body. At 17 KiB
        // per value, opening a thread used over 1 MiB of stack on the simulator.
        XCTAssertLessThanOrEqual(MemoryLayout<MobileChatView.Body>.stride, 8 * 1024)
    }

    func testSharedAgentConversation() async throws {
        let contact = reviewer(on: agentHost)
        let state = MobileAppState()
        state.isPaired = false
        var agent = AgentHubAgent(profile: contact.profile, modelLabel: contact.modelLabel)
        func pairedChat(_ agent: AgentHubAgent) -> some View {
            MobileAgentConversationView(source: .paired(.init(
                agent: agent, onDelete: {}, onBack: {}, onPair: {}, onOpenRemote: {}
            )))
        }
        // Copies can have the same profile ID. They must not share a mailbox or app owner.
        let paired = MobileAgentMenu(agent: agent, state: state, hasSession: false)
        let remote = MobileAgentMenu(contact: contact, canStart: true)
        XCTAssertEqual(remote, MobileAgentMenu(contact: contact, canStart: true))
        XCTAssertNotEqual(paired.mailboxID, remote.mailboxID)
        XCTAssertNotEqual(paired.appOwner, remote.appOwner)
        let localMenu = MobileAgentActionsSheet(menu: paired) { _ in }
        let remoteMenu = MobileAgentActionsSheet(menu: remote) { _ in }
        let localActions = localMenu.managed { _ in }
        let remoteActions = remoteMenu.managed { _ in }
        for feature in [AgentCapacity.editAgent, .memory, .subagents, .schedules, .email, .apps, .activity] {
            XCTAssertTrue(localActions.enabled(feature))
            XCTAssertTrue(remoteActions.enabled(feature))
        }
        XCTAssertTrue(localActions.supports(.clearMessages))
        XCTAssertFalse(remoteActions.supports(.clearMessages))
        try await capture("Mac agent actions", delay: .milliseconds(900), view: Color.clear.sheet(isPresented: .constant(true)) {
            localMenu.environmentObject(state).environment(FlowcyAgentState())
        })

        _ = try await captureAgent("Mac agent introduction", chat: pairedChat(agent), state: state)
        let suite = "SharedAgentConversation.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = RuntimeDirectory(defaults: defaults)
        directory.updateStatus(agentHost, on: contact.machine, route: "Direct")
        let linux = RuntimeChat(machine: contact.machine, agent: contact.agent, workspace: nil, initial: nil,
            directoryContact: contact, request: { _, _ in
                var reply = RuntimeReply()
                reply.conversations = []
                reply.cursor = .init(epoch: UUID(), revision: 1)
                return reply
            }, directory: directory)
        _ = try await captureAgent("Linux agent introduction", chat: linux, state: state)

        agent.primarySessionId = "mac-chat"
        state.messagesBySession["mac-chat"] = [
            ChatMessage(role: .user, content: "What should I check before merging?"),
            ChatMessage(role: .assistant, content: "Try the **model picker**. Switch clients, save the agent, then reopen it to check the selection.", isResponseComplete: true)
        ]
        _ = try await captureAgent("Mac agent conversation", chat: pairedChat(agent), messageCount: 2, state: state)
    }

    func testRuntimeAgentActions() async throws {
        let routes: [AgentCapacity] = [.editAgent, .memory, .subagents, .activity, .schedules, .events, .email, .apps]
        let state = MobileAppState()
        state.isPaired = false
        for invited in [false, true] {
            let contact = reviewer(on: invited ? runtimeStatus(permissions: RuntimePermission.invited) : agentHost)
            XCTAssertEqual(contact.needsAgentAccess, invited)
            XCTAssertEqual(contact.canEdit, !invited)
            XCTAssertEqual(contact.canEditAvatar, !invited)
            XCTAssertTrue(contact.supportsLiveBrowser)
            var selected: AgentMenuPage?
            let menu = MobileAgentActionsSheet(menu: .init(contact: contact, canStart: true)) { _ in
                XCTFail("Submenus must keep the agent sheet open")
            }
            let managed = menu.managed { selected = $0 }
            // Restricted devices can still discover a feature and open its access instructions.
            for feature in routes {
                selected = nil
                XCTAssertTrue(managed.enabled(feature))
                managed.perform(feature)
                XCTAssertEqual(selected, .feature(feature))
            }
            let title = invited ? "Runtime agent actions invited" : "Runtime agent actions"
            try await capture(title, delay: .milliseconds(900), view: Color.clear.sheet(isPresented: .constant(true)) {
                menu.environmentObject(state).environment(FlowcyAgentState())
            })
        }

        let offline = reviewer(on: agentHost, connected: false)
        let menu = MobileAgentActionsSheet(menu: .init(contact: offline, canStart: false)) { _ in XCTFail("Offline action") }
        let managed = menu.managed { _ in XCTFail("Offline navigation") }
        XCTAssertFalse(AgentCapacity.allCases.contains { managed.supports($0) })
        XCTAssertFalse(offline.supportsLiveBrowser)
        XCTAssertFalse(offline.canEditAvatar)
    }

    func testRuntimeAppPreviewRequiresExplicitReview() async throws {
        let definition: [String: JSONValue] = [
            "title": "Build status", "presentation": "mini_app",
            "app": ["id": .string(UUID().uuidString), "language": "javascript",
                    "source": "return {status: 'Ready'};", "interval": 60],
            "spec": ["root": "status", "elements": [
                "status": ["type": "Text", "props": ["text": "Waiting for the first refresh"]]
            ]]
        ]
        let app = try RuntimeAgentApp(definition)
        XCTAssertNotNil(app.code)
        var added = false
        try await capture("Runtime agent apps", view: Color.clear.sheet(isPresented: .constant(true)) {
            RuntimeAppPreview(app: app) { _ in added = true }
        })
        XCTAssertFalse(added)
    }

    func testRuntimeAvatarStudio() async throws {
        let state = MobileAppState()
        state.isPaired = false
        let contact = reviewer(on: agentHost)
        XCTAssertTrue(contact.sharesArtwork)
        try await capture("Runtime Avatar Studio", delay: .milliseconds(900), view: Color.clear.sheet(isPresented: .constant(true)) {
            contact.mobileAvatarStudio.environmentObject(state).environment(FlowcyAgentState())
        })
    }

    func testRuntimeModelShortcut() async throws {
        let suite = "RuntimeModelShortcut.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = RuntimeDirectory(defaults: defaults)
        let contact = reviewer(on: agentHost)
        try directory.recordContact(with: contact.machine, hostName: contact.machineName)
        directory.updateStatus(agentHost, on: contact.machine, route: "Direct")
        directory.updateAgents([contact.agent], on: contact.machine)
        let selection = AgentRuntimeSelection(directory: directory, editing: contact)
        let state = MobileAppState()
        state.isPaired = false
        try await capture("Runtime agent model", delay: .milliseconds(900), view: Color.clear.sheet(isPresented: .constant(true)) {
            MobileAgentEditorSheet(draft: .init(profile: contact.profile, isNew: false),
                                   runtime: selection, showModels: true) { _ in }
                .environmentObject(state).environment(FlowcyAgentState())
        })
        let sections = selection.modelSections(fallback: [])
        for catalog in try XCTUnwrap(agentHost.models) {
            let model = try XCTUnwrap(catalog.models.first)
            let choice = RemoteAgentSelection(machineID: contact.machineID, client: catalog.provider, model: model.id)
            XCTAssertTrue(sections.flatMap(\.models).contains { $0.id == choice.id })
            selection.modelKey = AgentModel.key(for: choice.id, provider: .remote)
            XCTAssertTrue(selection.canSave)
            let draft = try selection.modelDraft()
            XCTAssertEqual(draft.provider, catalog.provider)
            XCTAssertEqual(draft.model, model.id)
            XCTAssertNil(draft.tone)
            XCTAssertNil(draft.personality)
            XCTAssertEqual(draft.memory, contact.agent.memory)
            XCTAssertEqual(draft.petLookId, contact.agent.petLookId)
        }
    }

    func testUnifiedAgentDirectory() async throws {
        let state = MobileAppState()
        let local = AgentHubAgent(profile: AgentProfile(name: "Planner"), modelLabel: "Claude")
        let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: agentHost.name)
        var reviewer = RuntimeAgent(id: UUID(), name: "Reviewer", instructions: "", provider: .codex, model: nil)
        reviewer.symbol = "hammer.fill"
        reviewer.colorHex = AgentProfile.palette[2]
        reviewer.petLookId = MobilePetPreset.cat.rawValue
        let suite = "UnifiedAgentDirectory.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let live = RuntimeDirectory(defaults: defaults)
        try live.recordContact(with: machine, hostName: machine.name)
        live.updateStatus(agentHost, on: machine, route: "Direct")
        live.updateAgents([reviewer], on: machine)
        let remote = try XCTUnwrap(live.contacts.first)
        XCTAssertTrue(remote.canChat)
        var destination: FlowcyAgentView.Destination?
        let row = FlowcyAgentView.AgentRow(host: .runtime(remote)) { destination = .remote(remote.id) }
        try row.environmentObject(state).inspect().find(ViewType.Button.self).tap()
        XCTAssertEqual(destination, .remote(remote.id))
        let cloud = FlowcyAgentState()
        cloud.cloudContacts = try JSONDecoder().decode([CloudAgentContact].self, from: Data("""
            [{"id":"nova","name":"Nova","slug":"nova","instructions":"","status":"active","initials":"N",
              "tag":"Cloud","avatarStatus":"ready"}]
            """.utf8))
        func directory(_ runtime: RuntimeDirectory) -> some View {
            FlowcyAgentView(
                macAgents: [local], remoteAgents: runtime.contacts, desktopName: "Mac Studio",
                onSelectMac: { _ in }, onNewAgent: {}, onOpen: { _ in }
            )
            .mobileRuntimeAgentViews()
            .environmentObject(state).environment(cloud)
        }
        try await capture("Unified agent directory", view: directory(live))

        let reopened = RuntimeDirectory(defaults: defaults)
        let cached = try XCTUnwrap(reopened.contacts.first)
        XCTAssertEqual(cached.id, remote.id)
        XCTAssertEqual(cached.name, reviewer.name)
        XCTAssertEqual(cached.profile.petLookId, reviewer.petLookId)
        XCTAssertFalse(cached.isConnected)
        XCTAssertFalse(cached.canChat)
        XCTAssertFalse(cached.canEdit)
        try await capture("Cached agent directory", view: directory(reopened))
        let offlineChat = RemoteAgentConversation(contact: cached)
        let offlineWidth = try await captureAgent("Cached agent chat", chat: offlineChat)
        let liveChat = RuntimeChat(machine: machine, agent: reviewer, workspace: nil, initial: nil, directory: live)
        let liveWidth = try await captureAgent("Connected agent chat", chat: liveChat)
        XCTAssertEqual(offlineWidth, liveWidth, accuracy: 1)
    }

    func testRemoteAgentUsesAnimatedPresetsAndFallsBackToItsSymbol() async throws {
        let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: agentHost.name)
        var agent = RuntimeAgent(id: UUID(), name: "Reviewer", instructions: "", provider: .codex, model: nil)
        agent.symbol = "hammer.fill"
        for preset in MobilePetPreset.allCases {
            agent.petLookId = preset.rawValue
            let contact = RemoteAgentContact(machine: machine, agent: agent, status: agentHost, isConnected: true)
            let avatar = contact.mobileAvatar
            XCTAssertEqual(avatar.cacheKey, AgentKey(provider: "runtime", account: machine.id, id: agent.id.uuidString))
            guard case .atlas(_, _, _, let idleRow, let frames, _) = try await avatar.asset(for: .idle),
                  case .atlas(_, _, _, let workingRow, _, _) = try await avatar.asset(for: .working) else {
                return XCTFail("Missing animation for \(preset.rawValue)")
            }
            XCTAssertGreaterThan(frames, 1)
            XCTAssertNotEqual(idleRow, workingRow)
        }
        agent.petLookId = "mac-only-look"
        let contact = RemoteAgentContact(machine: machine, agent: agent, status: agentHost, isConnected: true)
        let avatar = contact.mobileAvatar
        let asset = try await avatar.asset(for: .idle)
        XCTAssertNil(asset)
        guard case .symbol("hammer.fill") = avatar.fallback else { return XCTFail("Missing symbol fallback") }
        XCTAssertEqual(contact.profile.petLookId, "mac-only-look")
    }

    func testRuntimeAgentCreationWithoutMac() async throws {
        let suite = "RuntimeAgentCreation.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = RuntimeDirectory(defaults: defaults)
        let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: agentHost.name)
        try directory.recordContact(with: machine, hostName: machine.name)
        directory.updateStatus(agentHost, on: machine, route: "Direct")
        let selection = AgentRuntimeSelection(directory: directory, machineID: nil)
        let sections = RemoteAgents.sections(on: machine, status: agentHost)
        XCTAssertEqual(sections.map(\.models).map(\.count), [2, 2, 2])
        let picker = MobileModelPickerSnapshot(selectedProvider: .remote, selectedModelID: sections.first?.models.last?.id,
                                              showsRuntimePicker: false)
        try await capture("Remote Models", delay: .milliseconds(900), view: Color.clear.sheet(isPresented: .constant(true)) {
            MobileModelPicker(snapshot: picker, sections: sections) { _ in }
        })
        let state = MobileAppState()
        state.isPaired = false
        let draft = MobileAgentEditorDraft(profile: .init(name: "Reviewer", petLookId: MobilePetPreset.cat.rawValue), isNew: true)
        try await capture("New agent on runtime", delay: .milliseconds(900), view: Color.clear.sheet(isPresented: .constant(true)) {
            MobileAgentEditorSheet(draft: draft, runtime: selection) { _ in }
                .environmentObject(state)
                .environment(FlowcyAgentState())
        })
        XCTAssertEqual(selection.machineID, machine.id)
        XCTAssertTrue(selection.canSave)
        XCTAssertEqual(selection.draft(draft.profile).petLookId, MobilePetPreset.cat.rawValue)

        var saved = RuntimeAgent(id: draft.id, name: draft.profile.name, instructions: "Review changes.",
                                 provider: .acp("gemini"), model: "gemini-pro")
        saved.petLookId = MobilePetPreset.dog.rawValue
        saved.memory = "Focus on Swift."
        directory.updateAgents([saved], on: machine)
        let contact = try XCTUnwrap(directory.contacts.first)
        let edit = AgentRuntimeSelection(directory: directory, editing: contact)
        try await capture("Edit agent on runtime", delay: .milliseconds(900), view: Color.clear.sheet(isPresented: .constant(true)) {
            MobileAgentEditorSheet(draft: .init(profile: contact.profile, isNew: false), runtime: edit) { _ in }
                .environmentObject(state)
                .environment(FlowcyAgentState())
        })
        XCTAssertTrue(edit.canSave)
        XCTAssertTrue(edit.canDelete)
        XCTAssertEqual(edit.draft(contact.profile).provider, .acp("gemini"))
        XCTAssertEqual(edit.draft(contact.profile).model, "gemini-pro")
        XCTAssertEqual(edit.draft(contact.profile).memory, saved.memory)
    }

    func testRuntimePersonalAgent() async throws {
        let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Home Server")
        let suite = "RuntimeAgentPages.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = RuntimeDirectory(defaults: defaults)
        directory.updateStatus(agentHost, on: machine, route: "Direct")
        var agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "Review changes.", provider: .codex, model: nil)
        agent.memory = "Check the macOS and iOS builds.\n\nAlways flag changes to the pairing protocol."
        let helper = RuntimeAgent(id: UUID(), name: "Reviewer", instructions: "Check the release.",
                                  provider: .claude, model: "sonnet")
        var assignment = RuntimeRun(submission: .init(agent: helper.id, provider: helper.provider, model: helper.model,
            prompt: "Verify that older clients can still pair with the updated runtime.", delegatedBy: agent.id))
        assignment.phase = .running
        let cursor = RuntimeConversationCursor(epoch: UUID(), revision: 1)
        let request: RuntimeAgentRequest = { command in
            var reply = RuntimeReply()
            switch command {
            case .agents: reply.agents = [agent, helper]
            case .workspaces: reply.workspaces = []
            case .runs: reply.runs = [assignment]
            case .conversations(let after, _):
                reply.cursor = cursor
                reply.conversations = after == cursor ? [] : RuntimeConversation.group([assignment])
            default: throw RuntimeFailure("Unexpected command")
            }
            return reply
        }
        for page in [AgentPage.memory, .schedules, .subagents] {
            XCTAssertTrue(page.isAvailable(on: agentHost))
        }
        try await capture("Remote Memory", delay: .milliseconds(900), view: Color.clear.sheet(isPresented: .constant(true)) {
            RuntimeMemoryEditor(agent: agent, machine: machine, directory: directory, request: request) { _ in }
        })
        try await capture("Remote Assignment", delay: .milliseconds(900), view: Color.clear.sheet(isPresented: .constant(true)) {
            RuntimeAgentPage(machine: machine, agent: agent, page: .subagents, directory: directory, request: request)
        })
        try await capture("Remote Schedule", delay: .milliseconds(900), view: Color.clear.sheet(isPresented: .constant(true)) {
            RuntimeRuleEditor(machine: machine, agent: agent, folders: [], creating: true,
                rule: .init(agent: agent.id, trigger: .daily, prompt: "Review overnight builds and report any failures.",
                            nextFire: .now.addingTimeInterval(3_600)), request: request) { _ in }
        })
        try await capture("Runtime hook", view: Color.clear.sheet(isPresented: .constant(true)) {
            RuntimeRuleEditor(machine: machine, agent: agent, folders: [], creating: true,
                rule: .init(agent: agent.id, trigger: .failed, prompt: "Identify the failure and suggest a fix."),
                request: request) { _ in }
        })
    }

    func testSubagentPermissionInMainChat() async throws {
        let state = MobileAppState()
        state.isPaired = false
        let owner = AgentHubAgent(profile: AgentProfile(name: "Nova"), modelLabel: "Codex", primarySessionId: "main")
        state.messagesBySession["main"] = [
            ChatMessage(role: .user, content: "Check the build before merging."),
            ChatMessage(role: .assistant, content: "The build passed. The test runner needs your permission to continue.",
                        isResponseComplete: true)
        ]
        state.pendingConfirmations = [.init(id: "test", sessionID: "main", projectID: owner.id, title: "Allow Bash?",
            message: "swift test", confirmLabel: "Allow", cancelLabel: "Deny", isDestructive: false,
            permission: .init(toolName: "Bash", summary: "swift test", inputJSON: #"{"command":"swift test"}"#,
                              alwaysAllowLabel: "Always allow this command"),
            subagent: .init(sessionID: "helper", title: "Test runner"))]
        let chat = MobileAgentConversationView(source: .paired(.init(
            agent: owner, onDelete: {}, onBack: {}, onPair: {}, onOpenRemote: {}
        )))
        try await capture("Subagent permission in main chat", delay: .milliseconds(900), view: chat
            .mobileRuntimeAgentViews()
            .environment(\.isAgentConversation, true)
            .environment(\.showsTranscriptMessageSlider, false)
            .environment(FlowcyAgentState())
            .environment(MobileCloudState())
            .environmentObject(state)) { window in
            let list = try XCTUnwrap(self.firstSubview(UICollectionView.self, in: window))
            XCTAssertGreaterThanOrEqual(list.numberOfItems(inSection: 0), 5)
        }
    }

    func testAgent() async throws {
        let suite = "RuntimeAgentChat.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = URL.temporaryDirectory.appending(path: suite)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RuntimeAgentHistoryCache(root: root)
        let directory = RuntimeDirectory(defaults: defaults, agentHistory: cache)
        let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Home Server")
        try directory.recordContact(with: machine, hostName: machine.name)
        directory.updateStatus(agentHost, on: machine, route: "Direct")
        var agent = RuntimeAgent(id: UUID(), name: "Reviewer", instructions: "Review changes.", provider: .codex, model: nil)
        agent.petLookId = MobilePetPreset.cat.rawValue
        let intro = RuntimeChat(machine: machine, agent: agent, workspace: nil, initial: nil, directory: directory)
        let idleWidth = try await captureAgent("Remote agent introduction", chat: intro)
        var turn = RuntimeRun(submission: .init(agent: agent.id, provider: .codex, prompt: "What should I check before merging?"))
        turn.phase = .running
        // Provider acceptance can arrive before any reply, without changing the phase.
        let readAt = Date()
        for read in [false, true] {
            turn.agentReadAt = read ? readAt : nil
            let snapshot = MobileChatTranscriptSnapshot(
                agentConversation: true, sessionID: turn.id.uuidString, messages: turn.agentMessages,
                isLoadingPrevious: false, showsEndLoading: false, isStreaming: true, isThinking: false,
                shouldScrollToBottom: false, scrollToBottomAnimated: true, hasMorePrevious: false,
                tailSpacer: MobileTranscriptLayout.agentTail
            )
            XCTAssertFalse(snapshot.showsTyping)
            let row = try XCTUnwrap(snapshot.items.first(where: \.isUserMessage))
            guard case .message(let prompt) = row.kind else { return XCTFail("Missing user bubble") }
            XCTAssertEqual(prompt.id, turn.submission.id)
            XCTAssertEqual(row.agentLayout?.showsReceipt, true)
            XCTAssertEqual(prompt.agentHasRead, read)
            XCTAssertEqual(prompt.agentReadAt, turn.agentReadAt)
            let working = RuntimeChat(machine: machine, agent: agent, workspace: nil, initial: turn, request: { [turn] _, _ in
                var reply = RuntimeReply()
                reply.runs = [turn]
                return reply
            }, directory: directory)
            let width = try await captureAgent(read ? "Remote agent read" : "Remote agent delivered",
                                               chat: working, messageCount: 1)
            // A project Stop button beside the agent composer would shrink the field.
            XCTAssertEqual(width, idleWidth, accuracy: 1)
        }
        turn.phase = .completed
        turn.session = "fixture"
        let events: [RuntimeRun.Event] = [
            .init(id: 1, kind: .status, text: "userMessage"),
            .init(id: 2, kind: .text, text: "Try the **model picker**. "),
            .init(id: 3, kind: .text, text: "Switch clients, save the agent, then reopen it to check the selection."),
            .init(id: 4, kind: .status, text: "completed")
        ]
        directory.updateAgents([agent], on: machine)
        let contact = try XCTUnwrap(directory.contacts.first)
        turn.conversationID = turn.id
        let chat = RuntimeChat(machine: machine, agent: agent, workspace: nil, initial: nil,
                               directoryContact: contact, request: { command, _ in
            var reply = RuntimeReply()
            if case .conversations = command {
                reply.conversations = RuntimeConversation.group([turn])
                reply.cursor = .init(epoch: UUID(), revision: 1)
                return reply
            }
            guard case .history(let id, _, let offset, _) = command, id == turn.id else {
                throw RuntimeFailure("Unexpected command")
            }
            var update = turn
            update.events = Array(events.dropFirst(offset))
            reply.runs = [update]
            return reply
        }, directory: directory)
        let completedWidth = try await captureAgent("Personal agent", chat: chat, messageCount: 2)
        XCTAssertEqual(completedWidth, idleWidth, accuracy: 1)
        let saved = await cache.load(machine: machine.id, agent: agent)
        XCTAssertEqual(saved.first?.agentReadAt, readAt)
        XCTAssertNil(saved.first?.session)
        let reopened = RuntimeDirectory(defaults: defaults, agentHistory: .init(root: root))
        let offline = try XCTUnwrap(reopened.contacts.first)
        XCTAssertFalse(offline.canChat)
        let restored = RuntimeChat(machine: machine, agent: agent, workspace: nil, initial: nil,
                                   directoryContact: offline, request: { _, _ in
            XCTFail("An offline contact must not request history or send messages")
            throw URLError(.notConnectedToInternet)
        }, directory: reopened)
        let cachedWidth = try await captureAgent("Remote agent cached history", chat: restored, messageCount: 2)
        XCTAssertEqual(cachedWidth, idleWidth, accuracy: 1)
    }

    private func captureAgent(_ name: String, chat: some View, messageCount: Int = 0,
                              state: MobileAppState? = nil) async throws -> CGFloat {
        var fieldWidth: CGFloat = 0
        try await capture(name, delay: .milliseconds(900), view: chat
            .mobileRuntimeAgentViews()
            .environment(MobileCloudState())
            .environmentObject(state ?? MobileAppState())) { window in
            let field = try XCTUnwrap(self.firstSubview(MentionChipTextView.self, in: window))
            XCTAssertEqual(field.accessibilityLabel, String(localized: "Message…"), name)
            fieldWidth = field.bounds.width
            XCTAssertGreaterThan(fieldWidth, 0, name)
            let bar = try XCTUnwrap(self.firstSubview(UINavigationBar.self, in: window))
            let item = try XCTUnwrap(bar.topItem)
            XCTAssertTrue(item.title?.isEmpty ?? true, "Unexpected navigation title in \(name)")
            // SwiftUI can install toolbar groups instead of individual UIKit buttons.
            XCTAssertTrue(!item.leadingItemGroups.isEmpty || item.leftBarButtonItems?.isEmpty == false,
                          "Missing agent controls in \(name)")
            let list = try XCTUnwrap(self.firstSubview(UICollectionView.self, in: window))
            if messageCount == 0 {
                XCTAssertEqual(field.accessibilityIdentifier, "agent-first-message-composer", name)
                XCTAssertEqual(list.numberOfItems(inSection: 0), 2, name)
            } else {
                XCTAssertEqual(field.accessibilityIdentifier, "chat-input", name)
                // A second runtime header pushes the transcript below the navigation bar.
                let top = list.convert(list.bounds, to: window).minY
                XCTAssertLessThanOrEqual(top, bar.convert(bar.bounds, to: window).maxY + 1, name)
                // Only the top and bottom spacers accompany these bubbles.
                XCTAssertEqual(list.numberOfItems(inSection: 0), messageCount + 2, name)
            }
        }
        return fieldWidth
    }

    private func firstSubview<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
        if let match = view as? T { return match }
        return view.subviews.lazy.compactMap { self.firstSubview(type, in: $0) }.first
    }

    private func capture(_ name: String, delay: Duration = .milliseconds(500), view: some View,
                         verify: @MainActor (UIWindow) throws -> Void = { _ in }) async throws {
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
        try verify(window)
    }
}
