import Testing
@testable import RxCodeChatKit

@MainActor
struct AgentAppRefreshTests {
    @Test func cancelledGestureStillAwaitsOneReply() async throws {
        var replies = 0
        let gesture = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            try await performAgentAppRefresh {
                await Task.yield()
                try Task.checkCancellation()
                replies += 1
            }
            #expect(replies == 1)
        }
        try await gesture.value
    }

    @Test func macFailureReachesCaller() async {
        struct Failure: Error {}
        await #expect(throws: Failure.self) {
            try await performAgentAppRefresh { throw Failure() }
        }
    }
}
