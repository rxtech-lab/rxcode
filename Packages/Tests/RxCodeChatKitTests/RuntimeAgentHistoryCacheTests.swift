import Foundation
import RuntimeProtocol
import RxCodeCore
import Testing
@testable import RxCodeChatKit

@MainActor
struct RuntimeAgentHistoryCacheTests {
    private let machine = ExecutionMachine(id: "build", direct: nil, relay: nil, name: "Build")
    private let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .codex, model: nil)
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    private func turn(parent: RuntimeRun? = nil) -> RuntimeRun {
        var run = RuntimeRun(submission: .init(agent: agent.id, parent: parent?.id, provider: agent.provider,
                                              model: agent.model, prompt: parent == nil ? "Check" : "Continue"))
        run.conversationID = parent?.conversationID ?? UUID()
        return run
    }

    @Test func publicBubblesAndCursorSurviveRelaunchWithoutProviderOrApprovalDetails() async throws {
        let cache = RuntimeAgentHistoryCache(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        var run = turn()
        run.phase = .waiting
        run.agentReadAt = Date(timeIntervalSince1970: 1_800_000_000)
        run.account = UUID()
        run.session = "provider session"
        run.pending = .init(detail: "Approve command?", expires: .distantFuture)
        run.events = [
            .init(id: 1, kind: .text, text: "Checking"),
            .init(id: 2, kind: .tool, text: "Bash", tool: .init(id: "private", name: "Bash",
                                                                inputJSON: "input", output: "output")),
            .init(id: 3, kind: .text, text: "Found a problem"),
            .init(id: 4, kind: .status, text: "Approve command?")
        ]
        let follow = turn(parent: run)
        cache.save([run, follow], machine: machine.id, agent: agent)
        // Wait for the serial write before reopening the same directory.
        let saved = await cache.load(machine: machine.id, agent: agent)
        #expect(saved.count == 2)
        let reopened = RuntimeAgentHistoryCache(root: root)
        let history = await reopened.load(machine: machine.id, agent: agent)
        let first = try #require(history.first)
        #expect(history.map(\.id) == [run.id, follow.id])
        #expect(first.agentMessages == run.agentMessages)
        #expect(first.agentMessages.first?.agentReadAt == run.agentReadAt)
        #expect(history.last?.agentMessages.first?.agentHasRead == false)
        #expect(first.pending == nil && first.session == nil && first.account == nil)
        #expect(first.events.map(\.id) == [1, 2, 3, 4])
        #expect(first.events.map(\.text) == ["Checking", "", "Found a problem", ""])
        #expect(first.events.compactMap(\.tool) == [RuntimeToolEvent(id: "", name: "")])
    }

    @Test func legacyProviderActivityRetainsReadEvidenceWithoutInventingATime() async throws {
        let cache = RuntimeAgentHistoryCache(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        var run = turn()
        run.phase = .running
        run.session = "starting"
        run.events = [.init(id: 1, kind: .tool, text: "Download Docker image")]
        cache.save([run], machine: machine.id, agent: agent)
        let starting = await cache.load(machine: machine.id, agent: agent)
        #expect(starting.first?.agentMessages.first?.agentHasRead == false)
        run.events.append(.init(id: 2, kind: .tool, text: "Read", tool: .init(id: "call", name: "Read")))
        run.phase = .interrupted
        cache.save([run], machine: machine.id, agent: agent)
        let restored = await cache.load(machine: machine.id, agent: agent)
        let prompt = try #require(restored.first?.agentMessages.first)
        #expect(prompt.agentHasRead == true)
        #expect(prompt.agentReadAt == nil)
    }

    @Test func unrelatedAndMalformedTurnsCannotReplacePersonalHistory() async {
        let cache = RuntimeAgentHistoryCache(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let run = turn()
        cache.save([run], machine: machine.id, agent: agent)
        var scheduled = turn()
        scheduled.automationID = UUID()
        let assignment = RuntimeRun(submission: .init(agent: agent.id, provider: agent.provider,
                                                       prompt: "Task", delegatedBy: UUID()))
        let project = RuntimeRun(submission: .init(workspace: UUID(), agent: agent.id, provider: agent.provider,
                                                    prompt: "Project"))
        var unrelated = turn(parent: run)
        unrelated.conversationID = UUID()
        for invalid in [[run, run], [run, unrelated], [scheduled], [assignment], [project]] {
            cache.save(invalid, machine: machine.id, agent: agent)
        }
        let history = await cache.load(machine: machine.id, agent: agent)
        #expect(history.map(\.id) == [run.id])
        #expect(await cache.load(machine: "other", agent: agent).isEmpty)
        let unrelatedAgent = RuntimeAgent(id: UUID(), name: agent.name, instructions: "", provider: .codex, model: nil)
        #expect(await cache.load(machine: machine.id, agent: unrelatedAgent).isEmpty)
    }

    @Test(arguments: ["revoked", "restricted", "deleted", "provider", "model"])
    func offlineHistorySurvivesModelEditsButNotLossOfAccessOrDeletion(_ change: String) async throws {
        let suite = "RuntimeAgentHistoryCacheTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let cache = RuntimeAgentHistoryCache(root: root)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let directory = RuntimeDirectory(defaults: defaults, agentHistory: cache)
        try directory.recordContact(with: machine, hostName: machine.name)
        var status = RuntimeStatus(name: machine.name, system: "Linux", architecture: "arm64", version: "test",
            cores: 4, memory: 0, uptime: 0, availableDisk: nil, active: 0, pending: 0, installed: [.codex],
            permissions: RuntimePermission.invited, lingers: nil, capabilities: [.agents, .conversations])
        directory.updateStatus(status, on: machine, route: "Direct")
        directory.updateAgents([agent], on: machine)
        let run = turn()
        cache.save([run], machine: machine.id, agent: agent)
        cache.save([run], machine: "other", agent: agent)
        let reopened = RuntimeDirectory(defaults: defaults, agentHistory: cache)
        let offline = try #require(reopened.contacts.first)
        #expect(!offline.isConnected && !offline.canChat && !offline.canEdit)
        let history = await reopened.agentHistory.load(machine: machine.id, agent: offline.agent)
        #expect(history.first?.id == run.id)

        reopened.updateStatus(status, on: machine, route: "Direct")
        switch change {
        case "revoked":
            #expect(throws: RuntimeFailure.self) {
                try reopened.applyStatusReply(.init(error: "Device is not paired"), on: machine, route: "Direct")
            }
        case "restricted":
            status.capabilities = ["agents"]
            reopened.updateStatus(status, on: machine, route: "Direct")
        case "deleted":
            reopened.updateAgents([], on: machine, changedID: agent.id)
        default:
            let updated = RuntimeAgent(id: agent.id, name: agent.name, instructions: "",
                                       provider: change == "provider" ? .claude : .codex,
                                       model: change == "model" ? "other" : nil)
            reopened.updateAgents([updated], on: machine)
            #expect(await cache.load(machine: machine.id, agent: updated).first?.id == run.id)
            var next = RuntimeRun(submission: .init(agent: updated.id, parent: run.id, provider: updated.provider,
                model: updated.model, prompt: "Continue", conversationID: run.conversationID))
            next.conversationID = run.conversationID
            cache.save([run, next], machine: machine.id, agent: updated)
            let restored = await cache.load(machine: machine.id, agent: updated)
            #expect(restored.map(\.id) == [run.id, next.id])
            #expect(restored.allSatisfy { $0.session == nil && $0.account == nil })
            return
        }
        #expect(await cache.load(machine: machine.id, agent: agent).isEmpty)
        #expect(await cache.load(machine: "other", agent: agent).first?.id == run.id)
    }
}
