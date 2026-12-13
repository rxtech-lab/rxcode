import Foundation
import RxAgentCore
import RxCodeCore
import XCTest
@testable import RxCode

final class SDKSteeringTests: XCTestCase {
    /// A client whose turn stays open until `finish()` and that records steers.
    private actor SteerableClient: RxAgentCore.AgentClient {
        let id: AgentClientID = .claudeCode
        let displayName = "Steerable"
        let provider: RxAgentCore.AgentProvider = .claudeCode
        nonisolated let capabilities: AgentCapabilities = []
        private(set) var steers: [String] = []
        private var continuation: AsyncStream<AgentEvent>.Continuation?

        func isAvailable() async -> Bool { true }
        nonisolated func send(_ request: AgentSendRequest) -> AsyncStream<AgentEvent> {
            AsyncStream { continuation in
                Task { await self.attach(continuation) }
            }
        }
        private func attach(_ continuation: AsyncStream<AgentEvent>.Continuation) {
            self.continuation = continuation
            continuation.yield(.sessionStarted(SessionStarted(nativeSessionID: "s1", model: nil)))
        }
        var isRunning: Bool { continuation != nil }
        func steer(turn: UUID, prompt: String, attachments: [AgentAttachment]) async -> Bool {
            steers.append(prompt)
            return true
        }
        func finish() {
            continuation?.yield(.turnEnded(TurnResult(isError: false, durationMS: 1, nativeSessionID: "s1")))
            continuation?.finish()
        }
        func cancel(turn: UUID) async { finish() }
    }

    private func request(_ streamID: UUID) -> BackendSendRequest {
        BackendSendRequest(
            streamId: streamID,
            prompt: "start",
            cwd: FileManager.default.temporaryDirectory.path,
            sessionId: nil,
            model: nil,
            effort: nil,
            permissionMode: .default,
            planMode: false,
            clientSessionKey: "steer-\(streamID)"
        )
    }

    private func runSteer(supportsSteering: Bool) async throws -> (Bool, [String]) {
        let client = SteerableClient()
        let backend = SDKAgentBackend(
            provider: .claudeCode,
            capabilities: RxCodeCore.AgentProvider.claudeCode.staticCapabilities,
            supportsSteering: supportsSteering,
            permissionServer: PermissionServer(),
            resolveClient: { _ in .init(client) }
        )
        let streamID = UUID()
        let stream = backend.send(request(streamID))
        let drain = Task { for await _ in stream {} }
        for _ in 0..<100 where !(await client.isRunning) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let steered = await backend.steer(streamId: streamID, prompt: "also run tests")
        await client.finish()
        await drain.value
        await backend.finalize(streamId: streamID)
        return (steered, await client.steers)
    }

    func testSteerReachesARunningSDKTurn() async throws {
        let (steered, steers) = try await runSteer(supportsSteering: true)
        XCTAssertTrue(steered)
        XCTAssertEqual(steers, ["also run tests"])
    }

    func testSteerIsDeclinedWhenBackendDoesNotSupportSteering() async throws {
        let (steered, steers) = try await runSteer(supportsSteering: false)
        XCTAssertFalse(steered)
        XCTAssertTrue(steers.isEmpty)
    }

    func testFinishedTurnDeclinesSteer() async {
        let backend = SDKAgentBackend(
            provider: .codex,
            capabilities: RxCodeCore.AgentProvider.codex.staticCapabilities,
            supportsSteering: true,
            permissionServer: PermissionServer(),
            resolveClient: { _ in nil }
        )
        let steered = await backend.steer(streamId: UUID(), prompt: "late")
        XCTAssertFalse(steered)
    }

    func testFactoryDisablesSteeringForSDKClients() {
        let backends = SDKBackendFactory.makeBackends(
            permissionServer: PermissionServer(),
            claudeBinary: { nil },
            codexBinary: { nil }
        )
        XCTAssertEqual(backends[.claudeCode]?.supportsSteering, false)
        XCTAssertEqual(backends[.codex]?.supportsSteering, false)
        XCTAssertEqual(backends[.acp]?.supportsSteering, false)
    }
}
