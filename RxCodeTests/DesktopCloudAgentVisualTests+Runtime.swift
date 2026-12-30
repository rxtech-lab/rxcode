import AppKit
import RuntimeProtocol
import RxAgentManagement
@testable import RxCodeChatKit
import RxCodeCore
import SwiftUI
import XCTest
@testable import RxCode

extension DesktopCloudAgentVisualTests {
    func testRuntimeFilePreview() async throws {
        captureScreenshots = true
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
        let host = NSHostingController(rootView: Color.clear.sheet(isPresented: .constant(true)) {
            preview.frame(width: 680, height: 570)
        })
        let window = NSWindow(contentViewController: host)
        window.setContentSize(.init(width: 800, height: 700))
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(opened)
        let frame = try XCTUnwrap(window.attachedSheet?.contentView?.superview)
        try attachScreenshot(of: frame, named: "macOS Runtime file preview")
    }

    func testRemoteAgentCreationAndTeam() async throws {
        captureScreenshots = true
        let suite = "test.runtime.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = RuntimeDirectory(defaults: defaults)
        let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")
        let status = RuntimeStatus(
            name: machine.name, system: "Linux", architecture: "arm64", version: "test", cores: 8, memory: 0,
            uptime: 0, availableDisk: nil, active: 0, pending: 0, installed: [.codex, .claude, .acp("gemini-cli")],
            permissions: [.status, .projects, .execute, .agents], lingers: nil,
            capabilities: [.agents, .manageAgents, .agentProfiles, .agentAvatars, .conversations]
        )
        try directory.recordContact(with: machine, hostName: machine.name)
        directory.updateStatus(status, on: machine, route: "Direct")
        let runtime = AgentRuntimeSelection(directory: directory, machineID: machine.id)
        var agent = RuntimeAgent(id: UUID(), name: "Reviewer", instructions: "Review builds.", provider: .codex, model: nil)
        agent.petLookId = "cat-buddy"
        directory.updateAgents([agent], on: machine)
        let contact = try XCTUnwrap(directory.contacts.first)
        let presentation = DesktopCloudAgentSheetState()
        var didEdit = false
        let remote = DesktopRemoteAgent(contact: contact, select: { presentation.page = .remoteAgent(contact.id) },
                                        edit: { didEdit = true })
        if case .frames(let frames, _)? = try await remote.avatar.asset(for: .working) {
            XCTAssertGreaterThan(frames.count, 1)
        } else {
            XCTFail("Expected the remote agent’s working animation")
        }
        remote.openChat()
        XCTAssertEqual(presentation.page, .remoteAgent(contact.id))
        remote.editAgent()
        XCTAssertTrue(didEdit)
        var restricted = status
        restricted.capabilities = ["agents", "conversations"]
        directory.updateStatus(restricted, on: machine, route: "Direct")
        let restrictedContact = try XCTUnwrap(directory.contacts.first)
        let readOnly = DesktopRemoteAgent(contact: restrictedContact, select: {}, edit: { XCTFail("Editing is unsupported") })
        XCTAssertTrue(readOnly.enabled(.chat))
        XCTAssertFalse(readOnly.supports(.editAgent))
        readOnly.editAgent()
        directory.updateStatus(status, on: machine, route: "Direct")

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DesktopCloudAgentFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let api = CloudAgentClient(baseURL: URL(string: "https://cloud-agent-fixture.example")!, session: session) { _ in "fixture" }
        let cloud = DesktopCloudAgentDirectory()
        cloud.setAccount("fixture-account", api: api)
        await cloud.refresh()
        XCTAssertNil(cloud.error)
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        state.agentProfiles = [AgentProfile(name: "Planner", instructions: "Plan workspace tasks.")]
        presentation.page = .team
        func team(_ remote: DesktopRemoteAgent) -> some View {
            HStack(spacing: 0) {
                AgentHubSidebar(
                    page: Bindable(presentation).page, onNew: { presentation.isPresented = true }, onNewCloud: {},
                    onNewCloudGroup: {}, onGroup: { _ in }, localAgent: { $0.managedAgent() }, onRemoteAccess: {},
                    cloud: cloud, onSelectCloud: { _ in }, cloudAgent: { $0.managedAgent(api: $1) }, onRetryAvatar: { _ in },
                    groupActions: { _ in .init(rename: {}, editMembers: {}, delete: {}) }, remoteAgents: [remote]
                )
                .frame(width: 272)
                Rectangle().fill(ClaudeTheme.divider).frame(width: 1)
                AgentTeamOverview(
                    sidebarVisible: .constant(true), onSelect: { _ in }, onNew: { presentation.isPresented = true },
                    cloud: cloud, onNewCloud: {}, onNewGroup: {}, onSignIn: {}, onSelectCloud: { _ in },
                    cloudAgent: { $0.managedAgent(api: $1) }, onRetryAvatar: { _ in }, onSelectGroup: { _ in },
                    localAgent: { $0.managedAgent() }, groupActions: { _ in .init(rename: {}, editMembers: {}, delete: {}) },
                    remoteAgents: [remote]
                )
            }
            .frame(width: 1240, height: 750)
            .background(ClaudeTheme.background)
            .sheet(isPresented: Bindable(presentation).isPresented) {
                AgentProfileEditor(profile: AgentProfile(name: "Scout", petLookId: "cat-buddy"), runtime: runtime)
            }
            .environment(state)
            .environment(WindowState())
        }
        let cached = try XCTUnwrap(RuntimeDirectory(defaults: defaults).contacts.first)
        XCTAssertEqual(cached.id, contact.id)
        let offline = DesktopRemoteAgent(contact: cached, select: {}, edit: { XCTFail("Offline profile is read-only") })
        XCTAssertFalse(offline.supports(.chat))
        XCTAssertFalse(offline.supports(.editAgent))
        let host = NSHostingController(rootView: team(offline))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        try await Task.sleep(for: .milliseconds(300))
        try attachScreenshot(of: host.view, named: "macOS Cached Remote Agents")
        host.rootView = team(remote)
        try await Task.sleep(for: .milliseconds(300))
        try attachScreenshot(of: host.view, named: "macOS Remote Agents")
        try await checkSheet(in: window, presentation: presentation, named: "macOS New Remote Agent",
                             minimumSize: NSSize(width: 820, height: 600))
        XCTAssertTrue(runtime.canSave)
    }

    func testCachedAgentOpensTheSharedComposerWhileReconnecting() async throws {
        captureScreenshots = true
        let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")
        var agent = RuntimeAgent(id: UUID(), name: "Reviewer", instructions: "", provider: .codex, model: nil)
        agent.petLookId = "cat-buddy"
        let contact = RemoteAgentContact(machine: machine, agent: agent, status: nil, isConnected: false)
        let remote = DesktopRemoteAgent(contact: contact, select: {}, edit: { XCTFail("Unexpected edit") })
        let chat = RemoteAgentConversation(contact: contact) { actions in
            remote.header(sidebarVisible: .constant(true), actions: actions)
        } page: { feature, actions in
            remote.page(feature, actions: actions)
        }
        .frame(width: 1120, height: 690)
        .environment(AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false))
        .environment(WindowState())
        let host = NSHostingController(rootView: chat)
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(450))
        func hasComposer(_ view: NSView) -> Bool {
            (view as? NSTextView)?.isEditable == true || view.subviews.contains(where: hasComposer)
        }
        XCTAssertTrue(hasComposer(host.view))
        try attachScreenshot(of: host.view, named: "macOS Cached Agent Chat")
    }

    func testRemotePersonalChat() async throws {
        captureScreenshots = true
        let suite = "test.runtime.chat.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = RuntimeDirectory(defaults: defaults)
        let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")
        try directory.recordContact(with: machine, hostName: machine.name)
        let status = RuntimeStatus(
            name: machine.name, system: "Linux", architecture: "arm64", version: "test", cores: 8, memory: 0,
            uptime: 0, availableDisk: nil, active: 0, pending: 0, installed: [.codex, .claude, .acp("gemini-cli")],
            permissions: Set(RuntimePermission.allCases), lingers: nil,
            models: [.init(provider: .codex, models: [.init(id: "review", name: "Review")]),
                     .init(provider: .claude, models: [.init(id: "sonnet", name: "Sonnet")]),
                     .init(provider: .acp("gemini-cli"), models: [.init(id: "gemini-pro", name: "Gemini Pro")])],
            capabilities: Set(RuntimeCapability.allCases))
        directory.updateStatus(status, on: machine, route: "Direct")
        var agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "Review changes.",
                                 provider: .acp("gemini-cli"), model: "gemini-pro")
        agent.petLookId = "cat-buddy"
        agent.tone = AgentTone.friendly.rawValue
        agent.memory = """
        ## Release reviews

        - Check the macOS and iOS builds.
        - Flag changes to the pairing protocol.
        - Summarize any remaining risks before recommending a merge.
        """
        directory.updateAgents([agent], on: machine)
        let contact = try XCTUnwrap(directory.contacts.first)
        let presentation = DesktopCloudAgentSheetState()
        let remote = DesktopRemoteAgent(contact: contact, select: {}, edit: { presentation.isPresented = true })
        var turn = RuntimeRun(submission: .init(agent: agent.id, provider: agent.provider, model: agent.model,
                                                prompt: "What should I check before merging?"))
        turn.session = "fixture"
        turn.phase = .completed
        turn.agentReadAt = turn.created
        turn.events = [.init(id: 1, kind: .status, text: "userMessage"),
                       .init(id: 2, kind: .text, text: "Try the **model picker**. "),
                       .init(id: 3, kind: .text, text: "Switch clients, save the agent, then reopen it to check the selection."),
                       .init(id: 4, kind: .status, text: "completed")]
        var live = turn
        live.phase = .running
        live.events.removeLast()
        var activity: AgentActivity?
        var controls: RemoteAgentChatActions?
        let chat = RuntimeChat(machine: machine, agent: agent, workspace: nil, initial: live,
            agentHeader: { actions in
                activity = actions?.activity
                controls = actions
                XCTAssertNotNil(actions?.memory)
                XCTAssertNotNil(actions?.schedules)
                XCTAssertNotNil(actions?.subagents)
                return AnyView(remote.header(sidebarVisible: .constant(true), actions: actions))
            },
            agentPage: { AnyView(remote.page($0, actions: $1)) },
            request: { command, _ in
                if case .agentMemory(agent.id, let memory) = command {
                    var reply = RuntimeReply()
                    reply.memory = try AgentMemoryFixture.reply(to: memory, agent: agent.id)
                    return reply
                }
                guard case .history(let id, _, let offset, _) = command, id == turn.id else {
                    throw RuntimeFailure("Unexpected command")
                }
                var update = live
                update.events = Array(live.events.dropFirst(offset))
                var reply = RuntimeReply()
                reply.runs = [update]
                return reply
            }, directory: directory)
        let selection = AgentRuntimeSelection(directory: directory, editing: contact)
        let content = chat.frame(width: 1120, height: 690)
            .agentMemoryPage { DesktopAgentMemoryView(source: $0) }
            .background(ClaudeTheme.background)
            .sheet(isPresented: Bindable(presentation).isPresented) {
                AgentProfileEditor(profile: contact.profile, selectedPane: .models, runtime: selection)
            }
            .environment(AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false))
            .environment(WindowState())
        let host = NSHostingController(rootView: content)
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(activity, .working)
        try attachScreenshot(of: host.view, named: "macOS Remote Chat Working")
        XCTAssertNotNil(accessibilityElement(in: window) { $0.accessibilityIdentifier?() == "agent-voice-call" })
        XCTAssertNil(accessibilityElement(in: window) { element in
            guard element.accessibilityRole?() == .button else { return false }
            let labels = [element.accessibilityLabel?(), element.accessibilityTitle?()]
            return labels.contains("Interrupt") || labels.contains("Stop")
        })
        live = turn
        let deadline = ContinuousClock.now + .seconds(3)
        while activity != .idle, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(activity, .idle)
        try attachScreenshot(of: host.view, named: "macOS Remote Chat")

        // Memory replaces the chat in the same window, as for an agent on this Mac.
        try XCTUnwrap(controls?.memory)()
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertNil(window.attachedSheet)
        XCTAssertEqual(controls?.selection, .memory)
        func memorySections(_ view: NSView) -> NSSegmentedControl? {
            if let control = view as? NSSegmentedControl, control.segmentCount == 3 { return control }
            return view.subviews.lazy.compactMap(memorySections).first
        }
        for (section, name) in ["Notes", "NoSQL", "Graph"].enumerated() {
            let sections = try XCTUnwrap(memorySections(host.view))
            sections.selectedSegment = section
            sections.sendAction(sections.action, to: sections.target)
            try await Task.sleep(for: .milliseconds(700))
            try attachScreenshot(of: host.view, named: "macOS Remote Memory \(name)")
        }
        controls?.show(.chat)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(controls?.selection, .chat)
        XCTAssertNil(memorySections(host.view))
        try await checkSheet(in: window, presentation: presentation, named: "macOS Remote Models",
                             minimumSize: NSSize(width: 820, height: 600))
        XCTAssertEqual(selection.draft(contact.profile).model, agent.model)

        let helper = RuntimeAgent(id: UUID(), name: "Reviewer", instructions: "Review the release.",
                                  provider: .claude, model: "sonnet")
        var review = RuntimeRun(submission: .init(agent: helper.id, provider: helper.provider, model: helper.model,
            prompt: "Check that older clients can still pair with the updated runtime.", delegatedBy: agent.id))
        review.phase = .running
        var notes = RuntimeRun(submission: .init(agent: helper.id, provider: helper.provider, model: helper.model,
            prompt: "Review the release notes against the merged changes.", delegatedBy: agent.id))
        notes.phase = .completed
        let request: RuntimeAgentRequest = { command in
            var reply = RuntimeReply()
            switch command {
            case .agents: reply.agents = [agent, helper]
            case .workspaces: reply.workspaces = []
            case .runs: reply.runs = [turn, notes, review]
            case .automations(let id):
                XCTAssertEqual(id, agent.id)
                reply.automations = [
                    .init(agent: id, trigger: .daily, prompt: "Check overnight builds and list any failures.",
                          nextFire: .now.addingTimeInterval(3_600)),
                    .init(agent: id, trigger: .weekly, prompt: "Summarize release blockers for the team.",
                          nextFire: .now.addingTimeInterval(86_400))
                ]
            default: throw RuntimeFailure("Unexpected command")
            }
            return reply
        }
        for (page, name) in [(AgentPage.schedules, "Schedule"), (.subagents, "Assignment")] {
            XCTAssertTrue(page.isAvailable(on: status))
            try await checkAgentSheet("macOS Remote \(name)", minimumSize: NSSize(width: 560, height: 520)) {
                RuntimeAgentPage(machine: machine, agent: agent, page: page, directory: directory, request: request)
            }
        }
    }
}

/// Answers memory requests like a runtime that already has some of each kind.
enum AgentMemoryFixture {
    static func reply(to request: AgentMemoryRequest, agent: UUID) throws -> AgentMemoryReply {
        switch request {
        case .notes:
            return .init(notes: [
                .init(agentId: agent, content: "Check the macOS and iOS builds.", kind: .preference),
                .init(agentId: agent, content: "Always flag changes to the pairing protocol.", kind: .fact)
            ])
        case .collections:
            return .init(catalog: .init(activeStore: "SQLite", collections: [.init(name: "builds", count: 2)]))
        case .documents:
            return .init(page: .init(records: [
                .init(id: "build-214", revision: "1", document: ["platform": "macOS", "result": "passed"]),
                .init(id: "build-215", revision: "1", document: ["platform": "iOS", "result": "failed"])
            ], pageToken: nil))
        case .graph:
            var graph = AgentMemoryGraph()
            let release = AgentMemoryGraph.Entity(id: UUID(), name: "Release")
            let tests = AgentMemoryGraph.Entity(id: UUID(), name: "Export Test")
            try graph.apply(.saveEntity(release))
            try graph.apply(.saveEntity(tests))
            try graph.apply(.saveRelationship(.init(id: UUID(), source: release.id, target: tests.id, label: "depends on")))
            return .init(graph: graph)
        case .addNote, .updateNote, .deleteNote, .changeGraph:
            throw MemoryDatabaseError.missingNote
        }
    }
}
