import Foundation
import RuntimeProtocol
import Testing
@testable import RxCodeChatKit

@MainActor @Test func runtimeNameSurvivesRefreshAndRelaunch() throws {
    let suite = "RuntimeNameTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let original = Data(#"[{"id":"a","name":"ubuntu","sshHost":"server.example","sshUser":"dev"},{"id":"b","name":"work"}]"#.utf8)
    defaults.set(original, forKey: "rxcode.executionMachines.v1")
    let directory = RuntimeDirectory(defaults: defaults)
    let stale = try #require(directory.machines.first)
    #expect(stale.name == "ubuntu")
    #expect(throws: RuntimeFailure.self) { try directory.rename(stale.id, to: " \n ") }
    #expect(throws: RuntimeFailure.self) { try directory.rename("missing", to: "Other") }
    try directory.rename(stale.id, to: "  zeta  ")
    #expect(directory.machines.map(\.name) == ["work", "zeta"])
    try directory.recordContact(with: stale, hostName: "ubuntu-02")

    let reopened = RuntimeDirectory(defaults: defaults)
    let renamed = try #require(reopened.machines.last)
    #expect(renamed.name == "zeta")
    #expect(renamed.hostName == "ubuntu-02")
    #expect(renamed.sshHost == "server.example")
    #expect(renamed.sshUser == "dev")
    try reopened.rename(renamed.id, to: renamed.hostName)
    #expect(reopened.machines.first?.name == "ubuntu-02")
    try reopened.recordContact(with: renamed, hostName: "ubuntu-03")
    #expect(RuntimeDirectory(defaults: defaults).machines.map(\.name) == ["ubuntu-03", "work"])
}

#if os(macOS)
import RxCodeCore
import SwiftUI
import RxMobileVoice
import ViewInspector

@MainActor @Test func runtimeDeviceAccessViews() async throws {
    let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")
    let local = String(repeating: "bc670a29f8145da2", count: 4)
    let peer = String(repeating: "1d2c9ae807ab3625", count: 4)
    let content = RuntimeAccessContent(machine: machine, local: local,
        devices: [local: Set(RuntimePermission.allCases), peer: RuntimePermission.invited], invite: {})
    let links = try content.inspect().findAll(ViewType.NavigationLink.self)
    #expect(links.count == 1)
    let link = try #require(links.first)
    #expect(try link.labelView().find(text: "1d2c 9ae8 07ab 3625").string() == "1d2c 9ae8 07ab 3625")
    let single = RuntimeAccessContent(machine: machine, local: local, devices: [local: [.devices]])
    #expect(try single.inspect().findAll(ViewType.NavigationLink.self).isEmpty)
    let page = NavigationStack(path: .constant([MachinePage.devices])) {
        Color.clear.navigationTitle("Runtime")
            .navigationDestination(for: MachinePage.self) { _ in content.navigationTitle("Device Access") }
    }
    .tint(ThemeColors.claude.accent)
    try await capture(page, size: CGSize(width: 560, height: 580), name: "device-access")
}

#if DEBUG
@MainActor @Test func runtimeVoiceTurn() async throws {
    let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Home Server")
    let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .codex, model: "gpt-5.4")
    var parent = RuntimeRun(submission: .init(agent: agent.id, provider: agent.provider, prompt: "Hi"))
    parent.phase = .completed
    parent.session = "test"
    var turns = [parent]
    let speech = ComposerSpeechRecognizer()
    speech.simulatedTranscript = "Check the build"
    let call = RuntimeVoiceCall(machine: machine, agent: agent, workspace: nil,
        timeline: Binding(get: { turns }, set: { turns = $0 }), speech: speech) { submission, destination in
        #expect(destination.id == machine.id)
        #expect(submission.prompt == "Check the build")
        #expect(submission.agent == agent.id)
        #expect(submission.parent == parent.id)
        #expect(submission.model == agent.model)
        return RuntimeRun(submission: submission)
    }
    try await capture(call, size: CGSize(width: 600, height: 620), name: "runtime-call",
                      delay: .milliseconds(2400), until: { turns.count == 2 })
    #expect(turns.count == 2)
}
#endif

@MainActor @Test func runtimePersonalAgentViews() async throws {
    let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Home Server")
    var status = RuntimeStatus(name: machine.name, system: "Linux", architecture: "arm64", version: "0.1.8",
        cores: 4, memory: 0, uptime: 0, availableDisk: nil, active: 0, pending: 0,
        installed: [.codex, .claude, .acp("antigravity")], permissions: Set(RuntimePermission.allCases), lingers: true)
    status.agentAutomation = true
    let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "Review changes and flag release risks.",
        provider: .acp("antigravity"), model: nil)
    let suite = "RuntimePicker.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let directory = RuntimeDirectory(defaults: defaults)
    try directory.recordContact(with: machine, hostName: machine.name)
    directory.updateStatus(status, on: machine, route: "Direct")
    let selection = AgentRuntimeSelection(directory: directory, machineID: machine.id)
    try await capture(Form { RuntimeAgentModelPicker(selection: selection, sections: []) }.formStyle(.grouped),
        size: CGSize(width: 620, height: 360), name: "runtime-models")
    try await capture(RuntimeRuleEditor(machine: machine, agent: agent, folders: [], creating: true,
        rule: .init(agent: agent.id, trigger: .daily, prompt: "Summarize open issues and prioritize blockers."),
        request: { _ in throw RuntimeFailure("Unexpected command") }) { _ in },
        size: CGSize(width: 620, height: 640), name: "runtime-schedule")
    var chat = RuntimeRun(submission: .init(agent: agent.id, provider: agent.provider, prompt: "Hi"))
    chat.phase = .completed
    chat.session = "chat"
    var background = chat
    background.automationID = UUID()
    #expect(MachineAgents.latest(agent, runs: [chat, background])?.automationID == nil)
    #expect(MachineAgents.latest(agent, runs: [background]) == nil)
}

@MainActor @Test func runtimeNameViews() async throws {
    var machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "ubuntu-01")
    machine.customName = "Home Server"
    let status = RuntimeStatus(
        name: machine.hostName, system: "Ubuntu 26.04", architecture: "arm64", version: "0.1.2",
        cores: 4, memory: 8_326_000_000, uptime: 86400, availableDisk: 100_820_000_000, active: 0,
        pending: 0, installed: [], permissions: Set(RuntimePermission.allCases), lingers: true,
        isolation: .init(docker: .missing), invites: true)
    let overview = NavigationStack {
        MachineOverview(machine: machine, status: status, route: "Encrypted relay", agents: 1, projects: 2, conversations: 3, invite: {})
    }
    try await capture(overview, size: CGSize(width: 620, height: 640), name: "overview")
    try await capture(RenameRuntimeSheet(machine: machine) { _ in }, size: CGSize(width: 460, height: 250), name: "rename")
    let isolation = NavigationStack {
        RuntimeIsolationContent(machine: machine.name, isolation: .init(docker: .missing), setUp: {})
            .navigationTitle("Job Isolation")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") {} } }
    }
    try await capture(isolation, size: CGSize(width: 620, height: 520), name: "isolation")
    try await capture(
        RuntimeImageSheet(image: RuntimeIsolation.defaultImage) { _ in }, size: CGSize(width: 460, height: 270),
        name: "isolation-image")
}

@MainActor @Test func localRuntimeDeploymentViews() async throws {
    let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build server",
                                   sshHost: "build.example", sshUser: "ubuntu")
    let overview = NavigationStack {
        MachineOverview(machine: machine, status: nil, route: nil, repair: {}, deploy: {})
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") {} } }
    }
    try await capture(overview, size: CGSize(width: 620, height: 580), name: "local-runtime-overview")

    func show(_ archive: LocalRuntimeArchive?) async throws {
        let server = RuntimeSSHSetup.ServerInfo(architecture: archive?.architecture ?? "arm64", version: RuntimeDistribution.preview)
        let view = NavigationStack {
            LocalRuntimeDeployment(address: "ubuntu@build.example", server: server, deploy: { _ in
                Issue.record("Deployment must require confirmation")
            }, archive: archive)
            .navigationTitle("Deploy Local Build")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") {} } }
        }
        try await capture(view, size: CGSize(width: 640, height: 560),
                          name: archive == nil ? "local-runtime-choose" : "local-runtime-review")
    }
    try await show(nil)
    if let path = ProcessInfo.processInfo.environment["RXCODE_TEST_RUNTIME_ARCHIVE"] {
        let archive = try await LocalRuntimeArchive.read(URL(filePath: path))
        try await show(archive)
    }
}

@MainActor @Test func signedOutRuntimeModelPicker() async throws {
    let suite = "RuntimeModelPicker.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let directory = RuntimeDirectory(defaults: defaults)
    let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")
    let client = RuntimeProvider.acp("antigravity-acp")
    let status = RuntimeStatus(
        name: machine.name, system: "Linux", architecture: "x86_64", version: "1",
        cores: 4, memory: 0, uptime: 0, availableDisk: nil, active: 0, pending: 0,
        installed: [.codex, .claude, client, .acp("opencode")], permissions: Set(RuntimePermission.allCases),
        lingers: true, models: [.init(provider: client, models: [], requiresSignIn: true)],
        capabilities: Set(RuntimeCapability.allCases))
    try directory.recordContact(with: machine, hostName: machine.name)
    directory.updateStatus(status, on: machine, route: "Direct")
    let selection = AgentRuntimeSelection(directory: directory, machineID: machine.id)
    selection.provider = client
    let picker = RuntimeAgentModelPicker(selection: selection, sections: [])
    #expect(try picker.inspect().find(text: "Not signed in").string() == "Not signed in")
    let view = NavigationStack {
        Form {
            AgentRuntimePicker(selection: selection, localName: "This Mac")
            Section { picker }
        }
        .formStyle(.grouped)
        .navigationTitle("Agent model")
    }
    try await capture(view, size: CGSize(width: 540, height: 270), name: "macOS")
}

@MainActor @Test func runtimeSSHSetupViews() async throws {
    let progress = SSHSetupProgress(.setup, checkTools: true)
    func show(_ name: String, result: String? = nil) async throws {
        let sheet = NavigationStack {
            SSHSetupStatusView(host: "studio.example.com", progress: progress, result: result, action: {})
                .navigationTitle("Set up over SSH")
        }
        try await capture(sheet, size: CGSize(width: 560, height: 580), name: name)
    }
    progress.report(.uploading, bytes: 0, total: 42_000_000)
    progress.report(.uploading, bytes: 27_500_000, total: 42_000_000)
    try await show("ssh-upload")
    progress.advance(to: .starting)
    try await show("ssh-install")
    try await show("ssh-connected", result: "You can now run agents on this server.")
}

@MainActor private func capture(_ view: some View, size: CGSize, name: String, delay: Duration = .milliseconds(450),
                                until ready: () -> Bool = { true }) async throws {
    let host = NSHostingController(rootView: Color.clear.sheet(isPresented: .constant(true)) {
        view.frame(width: size.width, height: size.height)
    })
    let window = NSWindow(contentViewController: host)
    window.setContentSize(CGSize(width: 820, height: 760))
    window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
    window.orderFront(nil)
    defer { window.orderOut(nil) }
    try await Task.sleep(for: delay)
    // A busy machine can need longer than the usual delay.
    let deadline = ContinuousClock.now.advanced(by: .seconds(15))
    while !ready(), .now < deadline { try await Task.sleep(for: .milliseconds(50)) }
    let sheet = try #require(window.attachedSheet)
    #expect(sheet.frame.width <= size.width)
    if let path = ProcessInfo.processInfo.environment["RXCODE_RUNTIME_CAPTURE"] {
        let frame = try #require(sheet.contentView?.superview)
        let rep = try #require(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
        frame.cacheDisplay(in: frame.bounds, to: rep)
        let url = URL(fileURLWithPath: path).appendingPathComponent("\(name).png")
        try rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}
#endif
