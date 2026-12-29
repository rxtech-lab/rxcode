import AppKit
import RuntimeProtocol
import RxAgentManagement
@testable import RxCodeChatKit
import RxCodeCore
import SwiftUI
import XCTest
@testable import RxCode

@MainActor
final class DesktopCloudAgentVisualTests: XCTestCase {
    private var captureScreenshots = false

    func testSubagentConfirmationInMainChat() async throws {
        captureScreenshots = true
        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        app.threadStore = .inMemory()
        let agent = AgentProfile(name: "Nova", agent: .init(provider: .claudeCode, model: "sonnet"))
        app.agentProfiles = [agent]
        let chat = WindowState()
        chat.generalRoute = .agents
        chat.selectedProject = app.agentConversationProject(agent)

        // A project assignment can need permission before the user has sent their first message.
        let helper = UUID().uuidString
        let turn = UUID()
        var job = AgentJob(agentId: agent.id, kind: .subagent, title: "Release notes", prompt: "Update the changelog",
                           status: .running, sessionKey: helper)
        job.projectGroupID = UUID()
        job.record(.init(id: turn, kind: .assignment, text: job.prompt))
        app.agentJobs = [job]
        app.updateState(helper) {
            $0.isStreaming = true
            $0.activeStreamId = turn
        }

        let bridge = ChatBridge()
        app.setupChatBridge(bridge, for: chat)
        let content = ChatView(showsStatusLine: false, inputAccessory: { EmptyView() },
                               aboveInputAccessory: { AgentConfirmationBanner() })
            .environment(\.isAgentConversation, true)
            .agentPromptUI()
            .environment(app)
            .environment(chat)
            .environment(bridge)
            .frame(width: 860, height: 620)
        let window = NSWindow(contentViewController: NSHostingController(rootView: content))
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        let decision = Task {
            await app.requestAgentConfirmation(.init(
                title: "Update the changelog?",
                message: "Add the verified fixes to **CHANGELOG.md**. Existing entries will stay in place.",
                confirmLabel: "Update Changelog"
            ), sessionKey: helper)
        }
        defer { decision.cancel() }
        let deadline = ContinuousClock.now + .seconds(4)
        while window.attachedSheet == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        let main = try XCTUnwrap(app.agentConversationSummary(agent)?.id)
        XCTAssertEqual(chat.currentSessionId, main)
        let prompt = try XCTUnwrap(app.agentConfirmations(forSession: main).first)
        XCTAssertEqual(prompt.sessionKey, helper)
        let sheet = try XCTUnwrap(window.attachedSheet)
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertNotNil(accessibilityElement(in: sheet) { $0.accessibilityIdentifier?() == "subagent-prompt-source" })
        let frame = try XCTUnwrap(sheet.contentView?.superview)
        try attachScreenshot(of: frame, named: "macOS Subagent confirmation in main chat")
        app.resolveAgentConfirmation(id: prompt.id, confirmed: true)
        let confirmed = await decision.value
        XCTAssertTrue(confirmed)
        XCTAssertTrue(app.agentConfirmations(forSession: main).isEmpty)
        XCTAssertTrue(app.agentConfirmations(forSession: helper).isEmpty)
    }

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
        let chat = RuntimeChat(machine: machine, agent: agent, workspace: nil, initial: live,
            agentHeader: { actions in
                activity = actions?.activity
                XCTAssertNotNil(actions?.memory)
                XCTAssertNotNil(actions?.schedules)
                XCTAssertNotNil(actions?.subagents)
                return AnyView(remote.header(sidebarVisible: .constant(true), actions: actions))
            },
            request: { command, _ in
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
        for (page, name) in [(AgentPage.memory, "Memory"), (.schedules, "Schedule"), (.subagents, "Assignment")] {
            XCTAssertTrue(page.isAvailable(on: status))
            try await checkAgentSheet("macOS Remote \(name)", minimumSize: NSSize(width: 560, height: 520)) {
                RuntimeAgentPage(machine: machine, agent: agent, page: page, directory: directory, request: request)
            }
        }
    }

    func testSharedAgentComposerAndLocalMailbox() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DesktopCloudAgentFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let api = CloudAgentClient(baseURL: URL(string: "https://settings-fixture.example")!, session: session) { _ in "fixture" }
        let directory = DesktopCloudAgentDirectory()
        directory.setAccount("group-fixture", api: api)
        await directory.refresh()
        let group = try XCTUnwrap(directory.groups.first)
        directory.mergeMessages([
            CloudMessage(id: "q", conversationId: group.id, seq: 1, senderType: "user", senderId: "owner",
                         senderName: "You", text: "@Researcher how did the build go?", createdAt: "2026-12-12T09:00:00Z"),
            CloudMessage(id: "a", conversationId: group.id, seq: 2, senderType: "agent", senderId: "research",
                         senderName: "Researcher", text: "The build passed. The preview is ready.", createdAt: "2026-12-12T09:01:00Z")
        ], lastReceivedSeq: 2, in: group.id)
        let context = DesktopCloudConversationContext(
            conversation: group, contacts: directory.contacts, directory: directory, api: api,
            groupActions: .init(rename: {}, editMembers: {}, delete: {}),
            onRefreshDirectory: {}, onRevoke: {}, onBack: {}
        )
        let appState = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        appState.cloudProjects = [.init(id: "workspace", name: "Cloud Workspace")]
        let content = DesktopCloudConversationView(sidebarVisible: .constant(true), context: context)
            .environment(appState)
            .environment(WindowState())
            .frame(width: 800, height: 560)
            .background(ClaudeTheme.background)
        let host = NSHostingController(rootView: content)
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(450))
        func findEditor(_ view: NSView) -> NSTextView? {
            if let text = view as? NSTextView, text.isEditable { return text }
            for child in view.subviews {
                if let match = findEditor(child) { return match }
            }
            return nil
        }
        let editor = try XCTUnwrap(findEditor(host.view))
        let groupEditorFrame = editor.convert(editor.bounds, to: host.view)
        let groupTrailingInset = host.view.bounds.maxX - groupEditorFrame.maxX
        editor.insertText("Review this ", replacementRange: NSRange(location: 0, length: 0))
        try await Task.sleep(for: .milliseconds(180))
        try attachScreenshot(of: host.view, named: "Mac Group Composer")
        editor.insertText("@", replacementRange: editor.selectedRange())
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNil(window.attachedSheet)
        try attachScreenshot(of: host.view, named: "Mac Group Suggestions")
        editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
        try await Task.sleep(for: .milliseconds(100))
        editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(editor.string, "Review this @Editor ")
        editor.insertText("@res", replacementRange: editor.selectedRange())
        try await Task.sleep(for: .milliseconds(150))
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(editor.string, "Review this @Editor @Researcher ")
        editor.insertText("@cloud", replacementRange: editor.selectedRange())
        try await Task.sleep(for: .milliseconds(350))
        editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(editor.string, "Review this @Editor @Researcher @Cloud Workspace ")
        XCTAssertEqual(editor.selectedRange().location, editor.string.utf16.count)
        try await Task.sleep(for: .milliseconds(200))
        try attachScreenshot(of: host.view, named: "Mac Group Chips")

        let contact = try XCTUnwrap(directory.contacts.first)
        let direct = try XCTUnwrap(directory.existingDirectConversation(for: contact))
        directory.mergeMessages([
            CloudMessage(id: "direct-question", conversationId: direct.id, seq: 1, senderType: "user", senderId: "owner",
                         senderName: "You", text: "@researcher is the preview ready?", createdAt: "2026-12-12T09:00:00Z"),
            CloudMessage(id: "direct-answer", conversationId: direct.id, seq: 2, senderType: "agent", senderId: "research",
                         senderName: "Researcher", text: "Yes, the preview is ready.", createdAt: "2026-12-12T09:01:00Z",
                         metadata: ["explicitReply": .bool(true), "replyQuote": .string("@researcher is the preview ready?")])
        ], lastReceivedSeq: 2, in: direct.id)
        let directContext = DesktopCloudConversationContext(
            conversation: direct, contacts: directory.contacts, directory: directory, api: api,
            groupActions: .init(rename: {}, editMembers: {}, delete: {}),
            onRefreshDirectory: {}, onRevoke: {}, onBack: {}
        )
        let chat = DesktopCloudConversationView(sidebarVisible: .constant(true), context: directContext)
            .environment(appState)
            .environment(WindowState())
            .frame(width: 1150, height: 560)
            .background(ClaudeTheme.background)
        let directHost = NSHostingController(rootView: chat)
        window.contentViewController = directHost
        window.setContentSize(directHost.view.fittingSize)
        try await Task.sleep(for: .milliseconds(350))
        try attachScreenshot(of: directHost.view, named: "Mac Direct Chat")
        let directEditor = try XCTUnwrap(findEditor(directHost.view))
        let directEditorFrame = directEditor.convert(directEditor.bounds, to: directHost.view)
        XCTAssertEqual(directEditorFrame.minX, groupEditorFrame.minX, accuracy: 1)
        XCTAssertEqual(directHost.view.bounds.maxX - directEditorFrame.maxX, groupTrailingInset, accuracy: 1)
        for token in ["@res", "@cl"] {
            directEditor.insertText(token, replacementRange: directEditor.selectedRange())
            try await Task.sleep(for: .milliseconds(350))
            directEditor.doCommand(by: #selector(NSResponder.insertTab(_:)))
        }
        XCTAssertEqual(directEditor.string, "@researcher @Cloud Workspace ")
        try await Task.sleep(for: .milliseconds(200))
        try attachScreenshot(of: directHost.view, named: "Mac Direct Chips")

        try await checkAgentSheet("Cloud Events") {
            AgentEventsSheet(agent: contact, api: api).frame(width: 600, height: 620)
        }
    }

    func testLocalAgentMailboxSheet() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DesktopCloudAgentFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        for empty in [true, false] {
            let host = empty ? "empty-inbox.example" : "settings-fixture.example"
            let api = CloudAgentClient(baseURL: URL(string: "https://\(host)")!, session: session) { _ in "fixture" }
            try await checkAgentSheet(empty ? "Local Agent Email Empty" : "Local Agent Email") {
                NavigationStack {
                    LocalAgentMailboxView(id: UUID(), name: empty ? "Bello" : "Editor", api: api)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) { Button("Done") {} }
                        }
                }
                .frame(width: 560, height: 580)
                .preferredColorScheme(.dark)
            }
        }
    }

    func testAgentSettingsPanes() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let agent = AgentProfile(name: "Workspace Planner", agent: .init(provider: .claudeCode, model: "sonnet"))
        state.agentProfiles = [agent]
        for pane in [AgentSettingsPane.profile, .models] {
            try await checkAgentSheet("macOS Agent \(pane)", minimumSize: NSSize(width: 820, height: 600)) {
                AgentProfileEditor(profile: agent, selectedPane: pane).environment(state)
            }
        }
    }

    func testGroupRenameSheet() async throws {
        try await checkAgentSheet("macOS Rename Group", minimumSize: NSSize(width: 420, height: 300)) {
            CloudGroupRenameSheet(name: "Release Group") { _ in }
        }
    }

    func testTeamShowsCloudContactsAndNewAgentUsesAFullHeightSheet() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DesktopCloudAgentFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let api = CloudAgentClient(baseURL: URL(string: "https://cloud-agent-fixture.example")!, session: session) { _ in "fixture" }
        let directory = DesktopCloudAgentDirectory()
        directory.setAccount("fixture-account", api: api)
        await directory.refresh()
        XCTAssertNil(directory.error)
        XCTAssertEqual(directory.contacts.map(\.name), ["Researcher", "Editor"])
        XCTAssertEqual(directory.groups.map(\.desktopDisplayName), ["Release Group"])

        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        state.agentProfiles = [AgentProfile(name: "Workspace Planner", instructions: "Plans local workspace tasks.")]
        let presentation = DesktopCloudAgentSheetState()
        let content = AgentTeamOverview(
            sidebarVisible: .constant(true), onSelect: { _ in }, onNew: {},
            cloud: directory, onNewCloud: { presentation.isPresented = true }, onNewGroup: {}, onSignIn: {},
            onSelectCloud: { _ in }, cloudAgent: { contact, api in contact.managedAgent(api: api) },
            onRetryAvatar: { _ in }, onSelectGroup: { _ in }, localAgent: { $0.managedAgent() },
            groupActions: { _ in .init(rename: {}, editMembers: {}, delete: {}) }
        )
        .environment(state)
        .environment(WindowState())
        .frame(width: 1080, height: 760)
        .background(ClaudeTheme.background)
        .sheet(isPresented: Bindable(presentation).isPresented) {
            CloudAgentProfileEditor(agent: nil, api: api, onSaved: {})
        }
        let host = NSHostingController(rootView: content)
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        try await Task.sleep(for: .milliseconds(150))
        try attachScreenshot(of: host.view, named: "macOS Cloud Agents Team")

        try await checkSheet(in: window, presentation: presentation, named: "macOS New Cloud Agent")
    }

    func testUnifiedSidebarShowsLocalAndCloudAgentsWithAvatarsAndChips() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DesktopCloudAgentFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let api = CloudAgentClient(baseURL: URL(string: "https://cloud-agent-fixture.example")!,
                                   session: session, accountID: "fixture-account") { _ in "fixture" }
        let directory = DesktopCloudAgentDirectory()
        directory.setAccount("fixture-account", api: api)
        await directory.refresh()
        XCTAssertNil(directory.error)
        let contact = try XCTUnwrap(directory.contacts.first)
        XCTAssertEqual(directory.existingDirectConversation(for: contact)?.id, "dm-research")
        XCTAssertEqual(directory.sidebarContacts.map(\.id), ["research", "edit"])
        XCTAssertNotNil(directory.conversation("dm-archived"))
        XCTAssertTrue(directory.unmatchedSidebarConversations.isEmpty)
        // The directory can omit userId. Idle and working still use the same account-scoped portrait.
        let avatar = contact.managedAgent(api: api).avatar
        XCTAssertEqual(avatar.cacheKey.account, "fixture-account")
        guard case .portrait(let idle) = try await avatar.asset(for: .idle),
              case .portrait(let working) = try await contact.managedAgent(api: api).avatar.asset(for: .working) else {
            return XCTFail("Missing cloud portrait")
        }
        XCTAssertTrue(idle === working)

        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        state.agentProfiles = [
            AgentProfile(
                name: "Bello",
                petLookId: PetLook.builtins.first?.id,
                instructions: "Should tapback my message if needed."
            ),
        ]
        let edits = DesktopCloudAgentSheetState()
        let local = try XCTUnwrap(state.agentProfiles.first)
        let selectedConversationID = try XCTUnwrap(directory.existingDirectConversation(for: contact)?.id)
        edits.page = .cloudConversation(selectedConversationID)
        let content = HStack(spacing: 0) {
            AgentHubSidebar(
                page: Bindable(edits).page,
                onNew: {},
                onNewCloud: {},
                onNewCloudGroup: {},
                onGroup: { _ in },
                localAgent: { profile in profile.editableAgent { edits.local = profile } },
                onRemoteAccess: {},
                cloud: directory,
                onSelectCloud: { selected in
                    XCTAssertEqual(selected.id, contact.id)
                    edits.page = .cloudConversation(selectedConversationID)
                },
                cloudAgent: { contact, api in contact.editableAgent(api: api) { edits.cloud = contact } },
                onRetryAvatar: { _ in },
                groupActions: { _ in .init(rename: {}, editMembers: {}, delete: {}) }
            )
            .frame(width: 272)
            Rectangle().fill(ClaudeTheme.divider).frame(width: 1)
            DesktopAgentTestHeader(selection: edits, local: local, contact: contact, api: api)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(ClaudeTheme.background)
        }
        .sheet(item: Bindable(edits).local) { AgentProfileEditor(profile: $0) }
        .sheet(item: Bindable(edits).cloud) { CloudAgentProfileEditor(agent: $0, api: api, onSaved: {}) }
        .environment(state)
        .frame(width: 760, height: 560)
        .preferredColorScheme(.dark)

        let host = NSHostingController(rootView: content)
        let window = NSWindow(contentViewController: host)
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(300))
        try attachScreenshot(of: host.view, named: "macOS Unified Agents Sidebar")
        func element(_ identifier: String) -> AnyObject? {
            accessibilityElement(in: window) { $0.accessibilityIdentifier?() == identifier }
        }

        let cases: [(String, String, AgentHubPage)] = [
            (local.id.uuidString, "agent-profile-\(local.displayName)", .agent(local.id)),
            (contact.id, "cloud-agent-profile-\(contact.name)", .cloudConversation(selectedConversationID))
        ]
        for (id, identifier, page) in cases {
            let avatarID = "agent-edit-avatar-\(id)"
            XCTAssertNil(element(avatarID), "An unselected agent should have no edit avatar in the sidebar")
            let row = try XCTUnwrap(element(identifier))
            let rowFrame = try XCTUnwrap(row.accessibilityFrame?())
            // The avatar is centered 33 points from the sidebar's leading edge.
            let avatarCenter = window.convertPoint(toScreen: host.view.convert(CGPoint(x: 33, y: 0), to: nil))
            XCTAssertTrue(rowFrame.contains(CGPoint(x: avatarCenter.x, y: rowFrame.midY)))
            XCTAssertEqual(row.accessibilityPerformPress?(), true)
            XCTAssertEqual(edits.page, page)
            XCTAssertNil(edits.local)
            XCTAssertNil(edits.cloud)
            let headerDeadline = ContinuousClock.now + .seconds(3)
            while element(avatarID) == nil, ContinuousClock.now < headerDeadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            let button = try XCTUnwrap(element(avatarID), "Missing main header avatar for \(id)")
            XCTAssertEqual(button.accessibilityPerformPress?(), true)
            let deadline = ContinuousClock.now + .seconds(5)
            while window.attachedSheet == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertEqual(edits.cloud?.id ?? edits.local?.id.uuidString, id)
            let sheet = try XCTUnwrap(window.attachedSheet)
            try await Task.sleep(for: .milliseconds(450))
            let view = try XCTUnwrap(sheet.contentView)
            let name = id == contact.id ? "Cloud" : "Local"
            try attachScreenshot(of: view.superview ?? view, named: "macOS Edit \(name) Agent")
            edits.local = nil
            edits.cloud = nil
            while window.attachedSheet != nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    func testSetupAndStudioSheetsForBothAgentTypes() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DesktopCloudAgentFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let api = CloudAgentClient(baseURL: URL(string: "https://studio-fixture.example")!, session: session) { _ in "fixture" }
        let directory = try await api.contacts()
        let agent = try XCTUnwrap(directory.contacts.first)
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let look = try XCTUnwrap(PetLook.builtins.first)
        let profile = AgentProfile(name: "Planner", petLookId: look.id, instructions: "Plan work.")
        try await checkAgentSheet("Agent Setup") {
            CloudAgentSetupView(agent: agent, api: api, onUpdated: {}).environment(state)
        }
        let reviewAPI = CloudAgentClient(baseURL: URL(string: "https://review-fixture.example")!, session: session) { _ in "fixture" }
        let character = try XCTUnwrap(PetSpriteCache.shared.atlas(for: look.character)?.frames.first?.first)
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 768, height: 1024, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.setFillColor(CGColor(gray: 0.93, alpha: 1))
        canvas.fill(CGRect(x: 0, y: 0, width: 768, height: 1024))
        let height = 600 * CGFloat(character.height) / CGFloat(character.width)
        canvas.draw(character, in: CGRect(x: 84, y: (1024 - height) / 2, width: 600, height: height))
        let opaque = try XCTUnwrap(NSBitmapImageRep(cgImage: XCTUnwrap(canvas.makeImage())).representation(using: .png, properties: [:]))
        let design = AvatarDesign(id: "front", image: try AvatarDesign.preview(AvatarDesign.cutout(opaque)),
                                  prompt: "A friendly companion with a round face", poses: AvatarDesign.presets, format: "live2d")
        let kinds: [AvatarBuildActivity.Kind] = [.design, .approval, .inspection, .layers, .assembly, .motions]
        var reviewing = AvatarBuildActivity(kinds)
        reviewing.start(.design, at: .now.addingTimeInterval(-48))
        reviewing.await(.approval)
        var drawing = reviewing
        drawing.start(.inspection, at: .now.addingTimeInterval(-9))
        drawing.update(.init(stage: .drawing("irises"), saved: ["backHair", "body", "face", "eyeWhites"]))
        var failed = drawing
        failed.fail("The irises pixels are misplaced or oversized. Keep the approved scale and registration.")
        let building = PetLookCreationSession(design: design, activity: drawing)
        building.isRunning = true
        building.status = "Drawing irises · 4/11 saved"
        let stuck = PetLookCreationSession(design: design, activity: failed)
        stuck.error = "The irises pixels are misplaced or oversized. Keep the approved scale and registration."
        func local(_ session: PetLookCreationSession) -> AnyView {
            AnyView(AgentAvatarStudio(local: profile, session: session, save: { _ in }))
        }
        // The approve button lives in the sheet's bottom bar, outside the hosted content view.
        try await checkAgentSheet("Local Avatar Review Sheet", minimumSize: NSSize(width: 880, height: 600)) {
            local(PetLookCreationSession(design: design, activity: reviewing)).environment(state)
        }
        let views = [
            ("Local Avatar Review", local(PetLookCreationSession(design: design, activity: reviewing))),
            ("Local Avatar Building", local(building)),
            ("Local Avatar Failed", local(stuck)),
            ("Local Avatar Activity", AnyView(AvatarBuildTracker(session: stuck).frame(width: 380))),
            ("Review Avatar Design", AnyView(AgentAvatarStudio(cloud: agent, api: reviewAPI, onUpdated: {}))),
            ("Cloud Avatar Studio", AnyView(AgentAvatarStudio(cloud: agent, api: api, onUpdated: {}))),
            ("Local Avatar Studio", AnyView(AgentAvatarStudio(local: profile, session: PetLookCreationSession(base: look), save: { _ in })))
        ]
        for (name, view) in views {
            let host = NSHostingController(rootView: view.environment(state).frame(width: 920, height: 640)
                .background(Color(nsColor: .windowBackgroundColor)))
            let window = NSWindow(contentViewController: host)
            window.isReleasedWhenClosed = false
            window.orderBack(nil)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(550))
            host.view.layoutSubtreeIfNeeded()
            XCTAssertGreaterThanOrEqual(host.view.bounds.height, 560)
            try attachScreenshot(of: host.view, named: name)
        }
    }

    func testToolsAndMailboxSheets() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DesktopCloudAgentFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let api = CloudAgentClient(baseURL: URL(string: "https://settings-fixture.example")!, session: session) { _ in "fixture" }
        let directory = try await api.contacts()
        let researcher = try XCTUnwrap(directory.contacts.first)
        let editor = try XCTUnwrap(directory.contacts.last)
        try await checkAgentSheet("Agent Tools") {
            CloudAgentMCPView(agent: researcher, api: api)
        }
        try await checkAgentSheet("Agent Email Address") {
            CloudAgentMailboxView(agent: researcher, api: api, onUpdated: {})
        }
        try await checkAgentSheet("Agent Mailbox") {
            CloudAgentMailboxView(agent: editor, api: api, onUpdated: {})
        }
    }

    private func checkAgentSheet(_ name: String, minimumSize: NSSize = NSSize(width: 540, height: 560),
                                 @ViewBuilder sheet: () -> some View) async throws {
        let presentation = DesktopCloudAgentSheetState()
        let view = sheet()
        let content = Color.clear.frame(width: 1000, height: 800)
            .sheet(isPresented: Bindable(presentation).isPresented) { view }
        let window = NSWindow(contentViewController: NSHostingController(rootView: content))
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        try await checkSheet(in: window, presentation: presentation, named: name, minimumSize: minimumSize)
    }

    private func checkSheet(in window: NSWindow, presentation: DesktopCloudAgentSheetState, named name: String,
                            minimumSize: NSSize = NSSize(width: 540, height: 560)) async throws {
        presentation.isPresented = true
        let deadline = ContinuousClock.now + .seconds(4)
        while window.attachedSheet == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        let sheet = try XCTUnwrap(window.attachedSheet)
        let sheetContent = try XCTUnwrap(sheet.contentView)
        try await Task.sleep(for: .milliseconds(550))
        sheetContent.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(sheet.contentLayoutRect.height, minimumSize.height)
        XCTAssertGreaterThanOrEqual(sheet.contentLayoutRect.width, minimumSize.width)
        try attachScreenshot(of: sheetContent.superview ?? sheetContent, named: name)
    }

    private func accessibilityElement(in window: NSWindow, matching matches: (AnyObject) -> Bool) -> AnyObject? {
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXRoleAttribute as CFString, &role)
        var nodes: [AnyObject] = [window]
        if let content = window.contentView { nodes.append(content) }
        var visited = Set<ObjectIdentifier>()
        while let node = nodes.popLast() {
            guard visited.insert(ObjectIdentifier(node)).inserted else { continue }
            if matches(node) { return node }
            nodes.append(contentsOf: (node.accessibilityChildren?() ?? []).map { $0 as AnyObject })
            if let view = node as? NSView { nodes.append(contentsOf: view.subviews) }
        }
        return nil
    }

    private func attachScreenshot(of view: NSView, named name: String) throws {
        let exportDir = ProcessInfo.processInfo.environment["RXCODE_EXPORT_CLOUD_AGENT_SCREENSHOT_DIR"]
        guard captureScreenshots || ProcessInfo.processInfo.environment["RXCODE_EXPORT_CLOUD_AGENT_SCREENSHOTS"] == "1"
                || exportDir != nil else { return }
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 6_000)
        if let exportDir {
            let folder = URL(fileURLWithPath: exportDir, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let filename = name.replacingOccurrences(of: " ", with: "-").lowercased() + ".png"
            try png.write(to: folder.appendingPathComponent(filename))
        }
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

private struct DesktopAgentTestHeader: View {
    let selection: DesktopCloudAgentSheetState
    let local: AgentProfile
    let contact: CloudAgentContact
    let api: CloudAgentClient

    var body: some View {
        if selection.page == .agent(local.id) {
            DesktopAgentHeader(agent: local.editableAgent { selection.local = local }, sidebarVisible: .constant(true),
                               subtitle: nil, pose: .idle, tint: Color(hex: local.colorHex)) { DesktopLocalTag() }
        } else {
            DesktopAgentHeader(agent: contact.editableAgent(api: api) { selection.cloud = contact }, sidebarVisible: .constant(true),
                               subtitle: nil, pose: .idle, tint: ClaudeTheme.accent) { DesktopCloudTag() }
        }
    }
}

@MainActor @Observable
private final class DesktopCloudAgentSheetState {
    var page: AgentHubPage = .team
    var local: AgentProfile?
    var cloud: CloudAgentContact?
    var isPresented = false
}
