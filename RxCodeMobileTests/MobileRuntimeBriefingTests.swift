import RuntimeProtocol
@testable import RxCodeChatKit
@testable import RxCodeMobile
import RxCodeSync
import XCTest

@MainActor
final class MobileRuntimeBriefingTests: XCTestCase {
    func testBriefingUsesOnlyFinalAssistantResponse() throws {
        var turn = RuntimeRun(submission: .init(workspace: UUID(), provider: .claude, prompt: "Check changes"))
        turn.events = [
            .init(id: 1, kind: .text, text: "Checking the branch."),
            .init(id: 2, kind: .tool, text: "Command output"),
            .init(id: 3, kind: .text, text: "All **three** "),
            .init(id: 4, kind: .text, text: "checks passed."),
            .init(id: 5, kind: .changes, text: "Diff"),
            .init(id: 6, kind: .status, text: "completed")
        ]
        XCTAssertEqual(turn.briefingResult, "All **three** checks passed.")
        turn.failure = "The client exited."
        XCTAssertEqual(turn.briefingResult, "The client exited.")
        turn.failure = nil
        turn.events = [.init(id: 1, kind: .text, text: String(repeating: "A", count: 7000))]
        XCTAssertEqual(turn.briefingResult.count, 6000)
        let privateChat = RuntimeRun(submission: .init(agent: UUID(), provider: .codex, prompt: "Plan dinner"))
        XCTAssertNil(privateChat.briefingThread)
    }

    func testBriefingLinksToLatestTurnAndInvalidatesPreviousResponse() async throws {
        let defaultsName = "RuntimeBriefing.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let directory = RuntimeDirectory(defaults: defaults)
        let host = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")
        try directory.recordContact(with: host, hostName: host.name)
        let status = RuntimeStatus(name: host.name, system: "Linux", architecture: "arm64", version: "1",
            cores: 2, memory: 0, uptime: 0, availableDisk: nil, active: 0, pending: 0,
            installed: [.codex], permissions: [.projects, .execute], lingers: true,
            capabilities: [.projects, .conversations])
        directory.updateStatus(status, on: host, route: "Direct")
        let folder = RuntimeWorkspace(id: UUID(), path: "dashboard", branch: "main", revision: nil, dirty: false)
        var first = RuntimeRun(submission: .init(workspace: folder.id, provider: .codex, prompt: "Check layout"))
        first.phase = .completed
        var second = RuntimeRun(submission: .init(workspace: folder.id, parent: first.id, provider: .codex, prompt: "Adjust spacing"))
        second.phase = .running
        var history = [first]
        var requests: [UUID] = []
        let session = PairedRuntimeSession(machine: .init(id: host.id, name: host.name, isConnected: true),
                                           directory: directory) { command in
            var reply = RuntimeReply()
            switch command {
            case .status: reply.status = status
            case .workspaces: reply.workspaces = [folder]
            case .runs: reply.runs = history
            case .fetch(let id, let offset):
                XCTAssertEqual(offset, 0)
                requests.append(id)
                var run = try XCTUnwrap(history.first { $0.id == id })
                run.events = [.init(id: 1, kind: .text, text: "Done with **\(run.submission.prompt)**")]
                reply.runs = [run]
            default: XCTFail("Unexpected request")
            }
            return reply
        }
        let state = MobileAppState(runtimeSession: session)
        func refresh() async throws -> GroupedBriefing {
            await session.refresh()
            state.applyRuntimeBriefingThreads(session.conversations.compactMap(\.briefingThread))
            return try XCTUnwrap(state.briefingGroups.first)
        }
        let initial = try await refresh()
        XCTAssertEqual(initial.branch, "")
        XCTAssertEqual(initial.threads.map(\.sessionId), [first.id.uuidString])
        await state.loadRuntimeBriefing(for: initial)
        XCTAssertEqual(state.branchBriefings.first?.briefing, "Done with **Check layout**")
        history.append(second)
        let active = try await refresh()
        XCTAssertEqual(active.threads.map(\.sessionId), [second.id.uuidString])
        XCTAssertTrue(state.branchBriefings.isEmpty)
        await state.loadRuntimeBriefing(for: active)
        XCTAssertEqual(requests, [first.id])
        history[1].phase = .completed
        let finished = try await refresh()
        await state.loadRuntimeBriefing(for: finished)
        XCTAssertEqual(requests, [first.id, second.id])
        XCTAssertEqual(state.branchBriefings.first?.briefing, "Done with **Adjust spacing**")
    }
}
