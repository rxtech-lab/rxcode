import Foundation
import RuntimeProtocol
import RxCodeCore
import Testing
@testable import RxCodeChatKit

/// Follows the same run rules as RuntimeHost, without starting an agent.
@MainActor
private final class FakeRuntime {
    var runs: [RuntimeRun] = []
    var workspaces: Set<UUID> = []
    var decisions: [Bool] = []
    var interrupted: [UUID] = []
    var submitted: [RuntimeSubmission] = []
    /// Requests that fail before the runtime is reachable again.
    var outages = 0
    /// Accept the next submission but lose the reply.
    var losesAcknowledgement = false
    /// Advances the active run each time it is fetched.
    var step: (inout RuntimeRun, Int) -> Void = { run, _ in run.phase = .completed }
    private var fetches = 0

    func handle(_ command: RuntimeCommand) async throws -> RuntimeReply {
        if outages > 0 {
            outages -= 1
            throw URLError(.timedOut)
        }
        var reply = RuntimeReply()
        switch command {
        case .runs: reply.runs = runs
        case .submit(let submission):
            submitted.append(submission)
            guard submission.workspace.map(workspaces.contains) == true else { throw RuntimeFailure("Unknown workspace") }
            if let previous = runs.first(where: { $0.submission.id == submission.id }) {
                reply.runs = [previous]
                break
            }
            var run = RuntimeRun(submission: submission)
            run.phase = .running
            run.session = "native"
            runs.append(run)
            fetches = 0
            if losesAcknowledgement {
                losesAcknowledgement = false
                throw URLError(.networkConnectionLost)
            }
            reply.runs = [run]
        case .fetch(let id, let after):
            let index = try #require(runs.firstIndex { $0.id == id })
            if runs[index].phase.active {
                fetches += 1
                step(&runs[index], fetches)
            }
            var run = runs[index]
            run.events = Array(run.events.dropFirst(after))
            reply.runs = [run]
        case .decide(let id, let approval, let allow):
            let index = try #require(runs.firstIndex { $0.id == id })
            guard runs[index].pending?.id == approval else { throw RuntimeFailure("Approval expired or already answered") }
            decisions.append(allow)
            runs[index].pending = nil
            runs[index].phase = .running
        case .interrupt(let id):
            let index = try #require(runs.firstIndex { $0.id == id })
            guard runs[index].phase.active else { throw RuntimeFailure("No active run") }
            interrupted.append(id)
            runs[index].phase = .interrupted
        default: Issue.record("Unexpected command")
        }
        return reply
    }

    func turn(
        _ project: UUID, _ conversation: UUID, client: RuntimeProvider = .codex, patience: Duration = .seconds(5)
    ) -> RemoteAgentTurn {
        RemoteAgentTurn(
            selection: .init(machineID: "server", client: client, model: "m"), project: project,
            conversation: conversation, machineName: "Build Server", interval: .milliseconds(5), patience: patience
        ) { try await self.handle($0) }
    }
}

private extension RuntimeRun {
    mutating func add(_ kind: Event.Kind, _ text: String) {
        events.append(.init(id: events.count + 1, kind: kind, text: text))
    }
}

@MainActor
struct RemoteAgentTests {
    private let project = UUID()
    private let conversation = UUID()

    private func runtime() -> FakeRuntime {
        let runtime = FakeRuntime()
        runtime.workspaces = [project]
        return runtime
    }

    @Test func selectionRoundTrips() {
        for client in [RuntimeProvider.codex, .claude, .opencode, .acp("gemini")] {
            for model in [nil, "gpt-5.4", "vendor/model::beta"] {
                let selection = RemoteAgentSelection(machineID: "server", client: client, model: model)
                #expect(RemoteAgentSelection(selection.id) == selection)
            }
        }
        #expect(RemoteAgentSelection("gpt-5.4") == nil)
        #expect(RemoteAgentSelection("client::model") == nil)
        #expect(RemoteAgentSelection(nil) == nil)
    }

    @Test func listsInstalledAgentsOfPermittedRuntimes() {
        func status(_ permissions: Set<RuntimePermission>) -> RuntimeStatus {
            .init(name: "host", system: "Linux", architecture: "arm64", version: "1", cores: 1, memory: 1, uptime: 1,
                  availableDisk: nil, active: 0, pending: 0, installed: [.codex, .acp("gemini")], permissions: permissions,
                  lingers: nil, clients: [.init(id: .acp("gemini"), name: "Gemini CLI", version: nil, path: "/gemini")])
        }
        let machines = ["open", "restricted", "offline"].map {
            ExecutionMachine(id: $0, direct: nil, relay: nil, name: $0.capitalized)
        }
        let statuses = ["open": status([.projects, .execute]), "restricted": status([.status])]
        let sections = RemoteAgents.sections(
            machines: machines, statuses: statuses,
            codex: [.init(provider: .codex, id: "gpt-5.4", displayName: "GPT 5.4")], claude: [])
        #expect(sections.map(\.title) == ["Open · Codex", "Open · Gemini CLI"])
        #expect(sections[0].models.map(\.id) == ["open::codex::", "open::codex::gpt-5.4"])
        #expect(sections[1].models.map(\.id) == ["open::acp:gemini::"])
        #expect(sections.flatMap(\.models).allSatisfy { $0.provider == .remote })
        let label = RemoteAgents.label(for: "open::acp:gemini::", machines: machines, statuses: statuses) { $1 }
        #expect(label == "Open · Gemini CLI")
    }

    private func catalogStatus(loading: Bool) -> RuntimeStatus {
        RuntimeStatus(name: "Server", system: "Linux", architecture: "arm64", version: "1", cores: 1, memory: 1,
            uptime: 1, availableDisk: nil, active: 0, pending: 0, installed: [.codex],
            permissions: [.projects, .execute], lingers: nil, models: [
                .init(provider: .codex, models: loading ? [] : [.init(id: "m", name: "Model")], loading: loading)
            ])
    }

    @Test func simultaneousPickersShareOnePoller() async throws {
        let machine = ExecutionMachine(id: "server", direct: nil, relay: nil, name: "Server")
        let discovery = RuntimeModelDiscovery()
        var polls = 0
        let request: @MainActor (RuntimeCommand) async throws -> RuntimeStatus = { command in
            guard case .status = command else { throw RuntimeFailure("Unexpected command") }
            polls += 1
            return catalogStatus(loading: polls == 1)
        }
        let first = Task { try await discovery.load(on: machine, interval: .milliseconds(5), request: request) }
        try await discovery.load(on: machine, interval: .milliseconds(5), request: request)
        try await first.value
        #expect(polls == 2)
    }

    @Test func failedDiscoveryAllowsExplicitProviderRetry() async throws {
        let machine = ExecutionMachine(id: "server", direct: nil, relay: nil, name: "Server")
        let discovery = RuntimeModelDiscovery()
        do {
            try await discovery.load(on: machine) { _ in throw URLError(.timedOut) }
            Issue.record("Expected the connection error")
        } catch let error as URLError {
            #expect(error.code == .timedOut)
        }
        var commands = [String]()
        try await discovery.load(on: machine, reloading: .codex, interval: .milliseconds(1)) { command in
            switch command {
            case .refreshModels(.codex): commands.append("reload")
            case .status: commands.append("status")
            default: throw RuntimeFailure("Unexpected command")
            }
            return catalogStatus(loading: commands.count == 1)
        }
        #expect(commands == ["reload", "status"])
    }

    @Test func listsModelsReportedByTheRuntime() {
        let gemini = RuntimeProvider.acp("gemini")
        let status = RuntimeStatus(
            name: "host", system: "Linux", architecture: "arm64", version: "1", cores: 1, memory: 1, uptime: 1,
            availableDisk: nil, active: 0, pending: 0, installed: [.opencode, gemini],
            permissions: [.projects, .execute], lingers: nil,
            models: [
                .init(provider: .opencode, models: [.init(id: "vendor/big", name: "Big")]),
                .init(provider: gemini, models: [], loading: true),
            ])
        let machines = [ExecutionMachine(id: "server", direct: nil, relay: nil, name: "Server")]
        let sections = RemoteAgents.sections(machines: machines, statuses: ["server": status], codex: [], claude: [])
        #expect(sections[0].models.map(\.id) == ["server::opencode::", "server::opencode::vendor/big"])
        #expect(sections[0].models.last?.displayName == "Big")
        #expect(sections[1].models.map(\.id) == ["server::acp:gemini::"])
        func label(_ id: String) -> String {
            RemoteAgents.label(for: id, machines: machines, statuses: ["server": status]) { $1 }
        }
        #expect(label("server::opencode::vendor/big") == "Server · Big")
        #expect(label("server::opencode::vendor/gone") == "Server · vendor/gone")
    }

    @Test func groupsModelsBySubscription() {
        let status = RuntimeStatus(
            name: "host", system: "Linux", architecture: "arm64", version: "1", cores: 1, memory: 1, uptime: 1,
            availableDisk: nil, active: 0, pending: 0, installed: [.opencode], permissions: [.projects, .execute],
            lingers: nil,
            models: [.init(provider: .opencode, models: [
                .init(id: "opencode/glm-5", name: "OpenCode API / GLM-5"),
                .init(id: "opencode-go/glm-5", name: "OpenCode Go / GLM-5"),
                .init(id: "local", name: "Local"),
                .init(id: "opencode/kimi", name: "OpenCode API / Kimi"),
                .init(id: "x/sonnet", name: "Sonnet", group: "Anthropic"),
            ], loading: true)])
        let machines = [ExecutionMachine(id: "server", direct: nil, relay: nil, name: "Server")]
        let sections = RemoteAgents.sections(machines: machines, statuses: ["server": status], codex: [], claude: [])
        let title = "Server · OpenCode (ACP)"
        #expect(sections.map(\.title) == [
            title, title + " · OpenCode Zen", title + " · OpenCode Go", title + " · Anthropic",
        ])
        #expect(sections.map { $0.models.map(\.displayName) } == [
            ["Default", "Local"], ["GLM-5", "Kimi"], ["GLM-5"], ["Sonnet"],
        ])
        #expect(sections[2].models.map(\.id) == ["server::opencode::opencode-go/glm-5"])
        #expect(Set(sections.map(\.id)).count == 4)
        let label = RemoteAgents.label(
            for: "server::opencode::opencode-go/glm-5", machines: machines, statuses: ["server": status]) { $1 }
        #expect(label == "Server · OpenCode Go · GLM-5")
    }

    private func withProfilePicker(
        catalogs: [RuntimeModelCatalog]?,
        permissions: Set<RuntimePermission> = [.projects, .agents, .execute],
        check: (AgentRuntimeSelection, ExecutionMachine, RuntimeStatus) throws -> Void
    ) throws {
        let suite = "RemoteAgentTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = RuntimeDirectory(defaults: defaults)
        let machine = ExecutionMachine(id: "build", direct: nil, relay: nil, name: "Build Server")
        let status = RuntimeStatus(
            name: machine.name, system: "Linux", architecture: "arm64", version: "1", cores: 1, memory: 1,
            uptime: 1, availableDisk: nil, active: 0, pending: 0, installed: [.codex, .claude, .acp("review")],
            permissions: permissions, lingers: nil,
            clients: [.init(id: .acp("review"), name: "Review CLI", version: nil, path: "/review")],
            models: catalogs)
        try directory.recordContact(with: machine, hostName: machine.name)
        directory.updateStatus(status, on: machine, route: "Direct")
        try check(AgentRuntimeSelection(directory: directory, machineID: machine.id), machine, status)
    }

    @Test func profileAndProjectPickersPreferServerModelsAndKeepACPGroupIDs() throws {
        try withProfilePicker(catalogs: [
            .init(provider: .codex, models: [.init(id: "shared", name: "Server Codex")]),
            .init(provider: .claude, models: [.init(id: "shared", name: "Server Claude")]),
            .init(provider: .acp("review"), models: [.init(id: "vendor/a::high", name: "A", group: "Team")]),
        ]) { selection, machine, status in
            let sections = selection.modelSections(fallback: [])
            #expect(sections.map(\.title) == ["Codex", "Claude Code", "Review CLI", "Review CLI · Team"])
            let models = sections.flatMap(\.models)
            #expect(models.map(\.id) == [
                "build::codex::", "build::codex::shared", "build::claude::", "build::claude::shared",
                "build::acp:review::", "build::acp:review::vendor/a::high",
            ])
            #expect(Set(models.map(\.key)).count == models.count)
            let projects = RemoteAgents.sections(machines: [machine], statuses: [machine.id: status],
                codex: [.init(provider: .codex, id: "mac-only", displayName: "Mac")], claude: [])
            #expect(projects.flatMap(\.models).map(\.key) == models.map(\.key))
            let label = RemoteAgents.label(for: "build::claude::shared", machines: [machine],
                statuses: [machine.id: status]) { _, _ in "Local name" }
            #expect(label == "Build Server · Server Claude")

            let profile = AgentProfile(name: "Scout")
            for model in models.reversed() {
                selection.modelKey = model.key
                let expected = try #require(RemoteAgentSelection(model.id))
                let draft = selection.draft(profile)
                #expect(draft.provider == expected.client)
                #expect(draft.model == expected.model)
                #expect(selection.modelKey == model.key)
            }
        }
    }

    @Test func modelPickersMarkOnlyTheClientThatRequestedSignIn() throws {
        let client = RuntimeProvider.acp("review")
        try withProfilePicker(catalogs: [
            .init(provider: .codex, models: [.init(id: "a", name: "A")]),
            .init(provider: .claude, models: []),
            .init(provider: client, models: [], requiresSignIn: true)
        ]) { selection, machine, status in
            let sections = selection.modelSections(fallback: [])
            #expect(sections.map(\.title) == ["Codex", "Claude Code", "Review CLI · Not signed in"])
            let projects = RemoteAgents.sections(machines: [machine], statuses: [machine.id: status], codex: [], claude: [])
            #expect(projects.last?.title == "Build Server · Review CLI · Not signed in")
            #expect(sections.last?.models.map(\.id) == ["build::acp:review::"])
            #expect(projects.flatMap(\.models).map(\.key) == sections.flatMap(\.models).map(\.key))
        }
    }

    @Test func profilePickerUsesLocalNativeCatalogsOnlyWhenMissingOnTheHost() throws {
        let fallback = [
            AgentModelSection(id: "codex", title: "Codex", provider: .codex, models: [
                .init(provider: .codex, id: "native", displayName: "Native"),
            ]),
            AgentModelSection(id: "claude", title: "Claude Code", provider: .claudeCode, models: [
                .init(provider: .claudeCode, id: "default", displayName: "Default"),
                .init(provider: .claudeCode, id: "opus", displayName: "Opus"),
            ]),
            AgentModelSection(id: "review", title: "Review CLI", provider: .acp, models: [
                .init(provider: .acp, id: "local-client::model", displayName: "Local ACP"),
            ]),
        ]
        try withProfilePicker(catalogs: nil, permissions: [.projects, .agents]) { selection, machine, status in
            #expect(selection.canSave)
            #expect(RemoteAgents.sections(machines: [machine], statuses: [machine.id: status],
                codex: [], claude: []).isEmpty)
            let sections = selection.modelSections(fallback: fallback)
            #expect(sections.flatMap(\.models).map(\.id) == [
                "build::codex::", "build::codex::native", "build::claude::", "build::claude::opus", "build::acp:review::",
            ])
        }
        try withProfilePicker(catalogs: [
            .init(provider: .codex, models: [], loading: true),
            .init(provider: .claude, models: []),
        ]) { selection, _, _ in
            let models = selection.modelSections(fallback: fallback).flatMap(\.models)
            #expect(models.map(\.id) == ["build::codex::", "build::claude::", "build::acp:review::"])
        }
    }

    @Test func profilePickerRejectsStaleHostAndClientSelections() throws {
        try withProfilePicker(catalogs: nil) { selection, _, _ in
            selection.model = "custom::variant"
            let initialKey = selection.modelKey
            for key in ["remote:other::claude::opus", "remote:build::acp:removed::one", "claudeCode:opus", ""] {
                selection.modelKey = key
                #expect(selection.modelKey == initialKey)
            }
        }
    }

    @Test func acceptsShortSSHAddresses() {
        #expect(RuntimeLink.address(" git@github.com:owner/repo.git\n") == "ssh://git@github.com/owner/repo.git")
        for address in ["https://github.com/owner/repo", "ssh://git@example.org:2222/owner/repo.git"] {
            #expect(RuntimeLink.address(address) == address)
        }
    }

    @Test func streamsEachEventOnce() async throws {
        let runtime = runtime()
        runtime.step = { run, fetch in
            switch fetch {
            case 1: run.add(.text, "Hel")
            case 2:
                run.add(.text, "lo")
                run.add(.tool, "Bash")
                run.add(.status, "hidden")
            default:
                run.add(.text, "Done")
                run.phase = .completed
            }
        }
        var events: [RemoteAgentTurn.Event] = []
        try await runtime.turn(project, conversation).run(prompt: "Hi") { events.append($0) } approve: { _, _ in false }
        #expect(events == [.text("Hel"), .text("lo"), .tool("Bash"), .text("Done")])
        #expect(runtime.submitted.first?.taskID == conversation)
        #expect(runtime.submitted.first?.workspace == project)
    }

    @Test func showsWhyTheRuntimeRefusedAJob() async throws {
        let runtime = runtime()
        runtime.step = { run, _ in
            run.failure = "Docker isn't installed on this runtime."
            run.phase = .failed
        }
        let error = await #expect(throws: RuntimeFailure.self) {
            try await runtime.turn(project, conversation).run(prompt: "Hi") { _ in } approve: { _, _ in false }
        }
        #expect(error?.message == "Docker isn't installed on this runtime.")
    }

    @Test func resumesTheConversationOnlyForTheSameClient() async throws {
        let runtime = runtime()
        try await runtime.turn(project, conversation).run(prompt: "One") { _ in } approve: { _, _ in false }
        try await runtime.turn(project, conversation).run(prompt: "Two") { _ in } approve: { _, _ in false }
        try await runtime.turn(project, UUID()).run(prompt: "Other chat") { _ in } approve: { _, _ in false }
        try await runtime.turn(project, conversation, client: .claude).run(prompt: "Switched") { _ in } approve: { _, _ in false }
        #expect(runtime.submitted.map(\.parent) == [nil, runtime.runs[0].id, nil, nil])
    }

    @Test func remoteCodingTurnsDefaultToAutoAndRespectExplicitAsk() async throws {
        let runtime = runtime()
        try await runtime.turn(project, conversation).run(prompt: "One") { _ in } approve: { _, _ in false }
        try await runtime.turn(project, conversation).run(prompt: "Two", permissionMode: .default) { _ in } approve: { _, _ in false }
        try await runtime.turn(project, conversation).run(prompt: "Three", permissionMode: .auto) { _ in } approve: { _, _ in false }
        #expect(runtime.submitted.map(\.permissionMode) == [nil, .ask, nil])
    }

    @Test func replacesARunThatOutlivedTheApp() async throws {
        let runtime = runtime()
        var left = RuntimeRun(submission: .init(workspace: project, provider: .codex, prompt: "Old", taskID: conversation))
        left.phase = .running
        left.session = "native"
        runtime.runs = [left]
        await #expect(throws: RuntimeFailure.self) {
            try await runtime.turn(project, conversation).run(prompt: "Observe") { _ in } approve: { _, _ in false }
        }
        #expect(runtime.interrupted.isEmpty)
        #expect(runtime.submitted.isEmpty)
        try await runtime.turn(project, conversation).run(prompt: "New", replacing: left.id) { _ in } approve: { _, _ in false }
        #expect(runtime.interrupted == [left.id])
        #expect(runtime.submitted.first?.parent == left.id)
    }

    @Test(arguments: [true, false]) func sendsTheApprovalAnswer(_ allow: Bool) async throws {
        let runtime = runtime()
        let approval = RuntimeApproval(detail: "rm build", expires: .now.addingTimeInterval(60))
        var asked: [String] = []
        runtime.step = { run, fetch in
            if fetch == 1 {
                run.pending = approval
                run.phase = .waiting
            } else if run.pending == nil {
                run.phase = .completed
            }
        }
        try await runtime.turn(project, conversation).run(prompt: "Hi") { _ in } approve: { _, detail in
            asked.append(detail)
            return allow
        }
        #expect(asked == ["rm build"])
        #expect(runtime.decisions == [allow])
    }

    @Test func withdrawsAnApprovalAnsweredElsewhere() async throws {
        let runtime = runtime()
        let approval = RuntimeApproval(detail: "rm build", expires: .now.addingTimeInterval(60))
        var withdrawn = false
        runtime.step = { run, fetch in
            if fetch == 1 { run.pending = approval }
            if fetch == 4 { run.pending = nil }
            if fetch == 6 { run.phase = .completed }
        }
        try await runtime.turn(project, conversation).run(prompt: "Hi") { _ in } approve: { _, _ in
            try? await Task.sleep(for: .seconds(30))
            withdrawn = Task.isCancelled
            return false
        }
        await Task.yield()
        #expect(withdrawn)
        #expect(runtime.decisions.isEmpty)
    }

    @Test func survivesLostRepliesWithoutSubmittingTwice() async throws {
        let runtime = runtime()
        runtime.outages = 2
        runtime.losesAcknowledgement = true
        try await runtime.turn(project, conversation).run(prompt: "Hi") { _ in } approve: { _, _ in false }
        #expect(runtime.runs.count == 1)
        #expect(runtime.submitted.count == 2)
    }

    @Test func leavesTheAgentRunningWhenTheConnectionIsLost() async throws {
        let runtime = runtime()
        runtime.step = { _, _ in runtime.outages = .max }
        let error = await #expect(throws: RuntimeFailure.self) {
            try await runtime.turn(project, conversation, patience: .milliseconds(30))
                .run(prompt: "Hi") { _ in } approve: { _, _ in false }
        }
        #expect(error?.message.contains("may still be working") == true)
        #expect(runtime.interrupted.isEmpty)
    }

    @Test func cancellingInterruptsTheAgent() async throws {
        let runtime = runtime()
        runtime.step = { _, _ in }
        let turn = runtime.turn(project, conversation)
        let task = Task { try await turn.run(prompt: "Hi") { _ in } approve: { _, _ in false } }
        while runtime.runs.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        task.cancel()
        _ = await task.result
        for _ in 0..<200 where runtime.interrupted.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(runtime.interrupted == [runtime.runs[0].id])
    }

    @Test func explainsAMissingWorkingCopyAndAFailedAgent() async throws {
        let runtime = runtime()
        let missing = await #expect(throws: RuntimeFailure.self) {
            try await runtime.turn(UUID(), conversation).run(prompt: "Hi") { _ in } approve: { _, _ in false }
        }
        #expect(missing?.message.contains("isn’t set up on Build Server") == true)
        runtime.step = { run, _ in run.phase = .failed }
        let failed = await #expect(throws: RuntimeFailure.self) {
            try await runtime.turn(project, conversation).run(prompt: "Hi") { _ in } approve: { _, _ in false }
        }
        #expect(failed?.message.contains("signed in") == true)
    }
}
