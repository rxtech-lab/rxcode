import AgentManagementUI
import AppKit
import RxAgentClients
import RxCodeChatKit
import RxCodeCore
import SwiftUI
import XCTest
@testable import RxCode

@MainActor
final class RemoteRuntimeChatTests: XCTestCase {
    private let codex = "server::codex::gpt-5.4"
    private var appState: AppState!

    override func setUp() async throws {
        appState = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
    }

    override func tearDown() async throws { appState = nil }

    private func problem(
        _ permissionMode: PermissionMode = .default, paired: Bool = true, prepare: (inout SessionStreamState) -> Void = { _ in }
    ) -> String? {
        let key = UUID().uuidString
        appState.updateState(key, prepare)
        return appState.remoteTurnProblem(sessionKey: key, model: codex, permissionMode: permissionMode, isPaired: { _ in paired })
    }

    func testBlocksOnlyTurnsTheRuntimeCannotRun() {
        XCTAssertNil(problem())
        XCTAssertNil(problem(.bypassPermissions))
        XCTAssertTrue(problem(paired: false)?.contains("no longer paired") == true)
        XCTAssertTrue(problem(.plan)?.contains("Plan mode") == true)
        XCTAssertTrue(problem { $0.worktreePath = "/tmp/worktree" }?.contains("worktree") == true)
        XCTAssertTrue(problem {
            $0.messages = [ChatMessage(role: .user, content: "Look", attachments: [
                Attachment(type: .file, name: "notes.txt", path: "/tmp/notes.txt"),
            ])]
        }?.contains("attached") == true)
    }

    func testRemoteChatsKeepTheirOwnSessionAndHaveNoThinkingLevels() async {
        XCTAssertEqual(AgentProvider(rawValue: "remote"), .remote)
        XCTAssertTrue(appState.modelDisplayLabel(codex, provider: .remote).hasSuffix("GPT 5.4"))
        let levels = await appState.backend(for: .remote).availableReasoningLevels()
        XCTAssertTrue(levels.isEmpty)
        // Pickers outside chats can't start a remote turn.
        XCTAssertFalse(appState.availableAgentModelSections(includeFlowcy: true).contains { $0.provider == .remote })
    }

    func testRemoteReplyKeepsItsOriginalFileLocationWhenTheHostChanges() async throws {
        let project = UUID()
        let key = UUID().uuidString
        appState.updateState(key) { $0.messages = [ChatMessage(role: .user, content: "Review the build.")] }
        func reply(on machine: String) async throws -> ChatMessage {
            _ = await appState.resolveStreamPreflight(
                streamId: UUID(), prompt: "Review the build.", cwd: "/fixture", cliSessionId: nil,
                sessionKey: key, agentProvider: .remote, model: "\(machine)::codex::", effort: nil,
                permissionMode: .default, registerMode: .default, projectId: project,
                includeIDEMCP: false, streamStart: .now)
            var state = try XCTUnwrap(appState.sessionStates[key])
            return state.makeStreamingAssistantMessage(content: "[Build](build.log)")
        }
        let first = try await reply(on: "first")
        let second = try await reply(on: "second")
        XCTAssertEqual(first.runtimeOrigin, .init(machineID: "first", workspaceID: project))
        XCTAssertEqual(second.runtimeOrigin, .init(machineID: "second", workspaceID: project))
    }

    func testReportsAnUnpairedRuntimeAndKeepsTheConversationID() async {
        let id = UUID().uuidString
        var request = BackendSendRequest(
            streamId: UUID(), prompt: "Hi", cwd: "/tmp", sessionId: id, model: "missing-\(id)::codex::",
            permissionMode: .default, clientSessionKey: id)
        request.projectID = UUID()
        let backend = appState.backend(for: .remote)
        var started: String?
        var failed = false
        for await event in await backend.send(request) {
            if case .system(let system) = event { started = system.sessionId ?? started }
            if case .result(let result) = event { failed = result.isError }
        }
        XCTAssertEqual(started, id)
        XCTAssertTrue(failed)
        let detail = await backend.consumeStderr(for: request.streamId)
        XCTAssertTrue(detail?.contains("no longer paired") == true, detail ?? "nil")
    }

    func testModelPopoverSwitchesBetweenThisMacAndRuntimes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = AgentClientManager(store: ACPClientStore(
            file: directory.appendingPathComponent("clients.json"), service: "test.acp.\(UUID().uuidString)"))
        // One agent shows its account and the other shows the widest warning.
        for (id, launch) in [("ready", ACPClient.Launch.custom(command: "my-client", args: [])),
                             ("broken", .binary(path: "/missing", args: []))] {
            try manager.saveProfile(ACPClientProfile(installation: ACPInstallation(id: id, registryID: nil, name: id, launch: launch)))
        }
        let appState = AppState(core: AppCore(), persistence: MockAppStatePersistence(),
                                agentClientManager: manager, startBackgroundServices: false)
        let sections = [
            AgentModelSection(id: "codex", title: "Codex", provider: .codex, models: [
                .init(provider: .codex, id: "gpt-5.4", displayName: "GPT 5.4"),
            ]),
            AgentModelSection(id: "remote:server:codex", title: "Build Server · Codex", provider: .remote, models: [
                .init(provider: .remote, id: "server::codex::", displayName: "Default"),
                .init(provider: .remote, id: codex, displayName: "GPT 5.4"),
            ]),
            // Left over from before the connection dropped.
            AgentModelSection(id: "remote:offline:codex", title: "Lab · Codex", provider: .remote, models: [
                .init(provider: .remote, id: "offline::codex::", displayName: "Default"),
            ]),
            AgentModelSection(id: "remote:server:claude", title: "Build Server · Claude Code", provider: .remote, models: [
                .init(provider: .remote, id: "server::claude::", displayName: "Default"),
                .init(provider: .remote, id: "server::claude::opus", displayName: "Opus"),
            ]),
        ]
        let machines = [
            RemoteAgents.Machine(id: "server", name: "Build Server", isConnected: true),
            RemoteAgents.Machine(id: "offline", name: "Lab", isConnected: false),
        ]
        for (name, machine, client, key) in [
            ("first-page", nil, "ready", nil), ("warning", nil, "broken", nil), ("mac", nil, "ready", "codex:gpt-5.4"),
            ("server", "server", nil, "remote:\(codex)"), ("offline", "offline", "ready", ""),
        ] as [(String, String?, String?, String?)] {
            let list = VStack(alignment: .leading, spacing: 0) {
                ComposerPopoverHeader(provider: client == nil ? .remote : .acp, model: client.map { "\($0)::model" } ?? codex,
                                      machines: machines,
                                      machine: .constant(machine), present: { _ in }, onError: { _ in })
                if let key {
                    ComposerModelList(sections: sections, remote: machines.first { $0.id == machine }, refreshing: false,
                                      selectedKey: key, goBack: client == nil ? nil : {}) { _ in }
                } else {
                    ThinkingLevelPicker(
                        modelTitle: "GPT 5.4", levels: ["low", "medium", "high"].map { ReasoningLevel(id: $0, displayName: $0.capitalized) },
                        selection: .constant("medium"), speed: nil, defaultTitle: "Medium", settingsEffort: nil, chooseModel: {})
                }
            }
                .environment(appState)
                .background(.background)
            let host = NSHostingView(rootView: list)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(400))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, 278)
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = "model-popover-\(name)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
