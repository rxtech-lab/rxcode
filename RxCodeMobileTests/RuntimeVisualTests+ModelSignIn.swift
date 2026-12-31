import RuntimeProtocol
@testable import RxCodeChatKit
import RxCodeCore
@testable import RxCodeMobile
import SwiftUI
import XCTest

extension RuntimeVisualTests {
    func testRuntimeModelSignIn() async throws {
        let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")
        let client = RuntimeProvider.acp("antigravity-acp")
        let host = RuntimeStatus(
            name: machine.name, system: "Linux", architecture: "x86_64", version: "1",
            cores: 4, memory: 0, uptime: 0, availableDisk: nil, active: 0, pending: 0,
            installed: [.codex, .claude, client, .acp("opencode")], permissions: Set(RuntimePermission.allCases),
            lingers: true, models: [
                .init(provider: .codex, models: [.init(id: "gpt-5.4", name: "GPT-5.4")]),
                .init(provider: .claude, models: [.init(id: "sonnet", name: "Sonnet")]),
                .init(provider: client, models: [], requiresSignIn: true),
                .init(provider: .acp("opencode"), models: [.init(id: "gemini-pro", name: "Gemini Pro")])
            ], capabilities: Set(RuntimeCapability.allCases))
        let sections = RemoteAgents.sections(on: machine, status: host)
        XCTAssertEqual(sections.map(\.title), ["Codex", "Claude Code", "Google Antigravity · Not signed in", "OpenCode 2"])
        let snapshot = MobileModelPickerSnapshot(selectedProvider: .remote, selectedModelID: sections.first?.models.last?.id,
                                                showsRuntimePicker: false)
        try await capture("Remote model sign-in", delay: .milliseconds(900), view: Color.clear.sheet(isPresented: .constant(true)) {
            MobileModelPicker(snapshot: snapshot, sections: sections) { _ in }
        })

        let suite = "ModelSignIn.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = RuntimeDirectory(defaults: defaults)
        try directory.recordContact(with: machine, hostName: machine.name)
        directory.updateStatus(host, on: machine, route: "Direct")
        let agent = RuntimeAgent(id: UUID(), name: "Reviewer", instructions: "", provider: client, model: nil)
        directory.updateAgents([agent], on: machine)
        let contact = RemoteAgentContact(machine: machine, agent: agent, status: host, isConnected: true)
        let selection = AgentRuntimeSelection(directory: directory, editing: contact)
        let state = MobileAppState()
        state.isPaired = false
        try await capture("Agent sign-in", delay: .milliseconds(900), view: Color.clear.sheet(isPresented: .constant(true)) {
            MobileAgentEditorSheet(draft: .init(profile: contact.profile, isNew: false),
                                   runtime: selection, showModels: true) { _ in }
                .environmentObject(state).environment(FlowcyAgentState())
        })
        let draft = try selection.modelDraft()
        XCTAssertEqual(draft.provider, client)
        XCTAssertNil(draft.model)
    }
}
