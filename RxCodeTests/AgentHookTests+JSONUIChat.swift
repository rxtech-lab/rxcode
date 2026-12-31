import RxCodeCore
import RxCodeChatKit
import RxCodeSync
import XCTest
@testable import RxCode

extension AgentHookTests {
    func testJSONUIChatPreservesDraftAndRejectsSwitchedSession() async throws {
        let agent = try addAgent("Coordinator")
        state.agentIntakeClock = clock
        let window = WindowState()
        window.selectedProject = state.agentConversationProject(try XCTUnwrap(state.agentProfile(id: agent.id)))
        window.currentSessionId = agent.session
        window.inputText = "Unsent draft"
        let message = try XCTUnwrap(JSONUIChatMessage(["type": "send_message", "text": "Continue"]))
        let delivery = try state.chatActionHost(window: window, session: agent.session)(message)
        let id = UUID()
        try await delivery.send(id)
        try await delivery.send(id)
        XCTAssertEqual(window.inputText, "Unsent draft")
        let received = state.stateForSession(agent.session).messages.filter { $0.id == id }
        XCTAssertEqual(received.map(\.content), ["Continue"])
        window.currentSessionId = nil
        do {
            try await delivery.send(UUID())
            XCTFail("A stale card must never create another session")
        } catch JSONUIChatError.stale {}
        do {
            try await state.receiveAgentMessage(agent.id, text: "Continue", expectedSessionID: agent.session) {
                self.state.allSessionSummaries.removeAll { $0.id == agent.session }
                return []
            }
            XCTFail("A cleared chat cannot be replaced while its message waits")
        } catch JSONUIChatError.stale {}
        XCTAssertNil(state.agentConversationSummary(try XCTUnwrap(state.agentProfile(id: agent.id))))
    }

    func testJSONUIChatPhoneReceiptAndProjectMismatch() async throws {
        let agent = try addAgent("Coordinator")
        state.agentIntakeClock = clock
        var request = AgentRequestPayload(operation: .sendChatAction, text: "Run the tests", messageSessionID: agent.session)
        request.chatProjectID = project.id
        do {
            _ = try await state.performPhoneAgentRequest(request)
            XCTFail("The session belongs to the agent")
        } catch JSONUIChatError.stale {}
        request.chatProjectID = agent.id
        let decoded = try JSONDecoder().decode(AgentRequestPayload.self, from: JSONEncoder().encode(request))
        let first = try await state.performPhoneAgentRequest(decoded)
        let retry = try await state.performPhoneAgentRequest(decoded)
        XCTAssertEqual(first.sessionID, agent.session)
        XCTAssertEqual(retry.sessionID, first.sessionID)
        request.text = "Different message"
        do {
            _ = try await state.performPhoneAgentRequest(request)
            XCTFail("A receipt must only acknowledge its original request")
        } catch JSONUIChatError.stale {}
        XCTAssertEqual(state.stateForSession(agent.session).messages.filter { $0.id == request.clientRequestID }.count, 1)
    }

    func testJSONUIChatDispatchesProjectMessageWithoutInterruptingBusyThread() async throws {
        let session = addConversation(to: project.id)
        var request = AgentRequestPayload(operation: .sendChatAction, text: "Verify changes", messageSessionID: session)
        request.chatProjectID = project.id
        do {
            _ = try await state.performPhoneAgentRequest(request)
            XCTFail("An in-progress project turn cannot be interrupted")
        } catch JSONUIChatError.busy {}
        state.finalizeStreamSession(for: session)
        let receipt = try await state.performPhoneAgentRequest(request)
        XCTAssertEqual(receipt.sessionID, session)
        try await waitUntil("card prompt") { await self.backend.receivedRequests.count == 1 }
        let sent = await backend.receivedRequests.first
        XCTAssertEqual(sent?.prompt, "Verify changes")

        for provider in AgentProvider.allCases { state.agentBackendOverrides[provider] = backend }
        let newID = UUID().uuidString
        await backend.enqueueScript([.systemInit(sessionId: newID), .result(sessionId: newID)], forCwd: project.path)
        var start = AgentRequestPayload(operation: .sendChatAction, text: "Start here")
        start.chatProjectID = project.id
        let result = try await state.performPhoneAgentRequest(start)
        XCTAssertEqual(result.sessionID, newID)
        let repeated = try await state.performPhoneAgentRequest(start)
        XCTAssertEqual(repeated.sessionID, newID)
        let count = await backend.receivedRequests.count
        XCTAssertEqual(count, 2)
    }
}
