import RxCodeCore
import RxCodeSync
import Synchronization
import XCTest

extension MobileAgentConversationUITests {
    @MainActor
    func testDirectionalTimesAndImmediateScrolling() throws {
        continueAfterFailure = false
        let agent = AgentProfile(name: "Harper")
        let thread = UUID().uuidString
        let session = SessionSummary(id: thread, projectId: agent.id, title: agent.name, updatedAt: .now,
                                     isPinned: false, isArchived: false, isStreaming: false)
        let hub = AgentHubSnapshot(agents: [.init(profile: agent, modelLabel: "Codex", primarySessionId: thread)])
        var messages = (1...36).map { index in
            ChatMessage(role: index.isMultiple(of: 2) ? .assistant : .user,
                        content: index.isMultiple(of: 2) ? "All checks passed for build #\(index)." : "Check build #\(index) on iPhone.",
                        timestamp: .now.addingTimeInterval(Double(index - 40) * 60))
        }
        let question = ChatMessage(role: .user, content: "Is the release ready to review?", timestamp: .now.addingTimeInterval(-120))
        let answer = ChatMessage(role: .assistant, content: "Yes, the iPhone build is ready.", timestamp: .now.addingTimeInterval(-60))
        messages += [question, answer]
        let server = MockRelayServer(fixtures: .init(projects: [], sessions: [session], branchBriefings: [],
            briefingPlans: [], briefingDocuments: [], threadSummaries: [], messagesBySession: [thread: messages], agentHub: hub))
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", server.relayURL,
                               "-uitest-desktop-pubkey", server.desktopPublicKeyHex, "-flowcy.assistant.selection", agent.id.uuidString]
        app.launch()
        app.buttons["Agent"].firstMatch.tap()
        let incoming = app.staticTexts[answer.content].firstMatch
        let outgoing = app.staticTexts[question.content].firstMatch
        XCTAssertTrue(incoming.waitForExistence(timeout: 15))
        keepScreenshot("Agent conversation", in: app)
        for (bubble, shift, label) in [(incoming, -86.0, "Incoming sent time"), (outgoing, 86.0, "Outgoing sent time")] {
            let point = bubble.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let shot = expectation(description: label)
            let frame = Mutex<Data?>(nil)
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.65) {
                let png = XCUIScreen.main.screenshot().pngRepresentation
                frame.withLock { $0 = png }
                shot.fulfill()
            }
            point.press(forDuration: 0.05, thenDragTo: point.withOffset(CGVector(dx: shift, dy: 1)),
                        withVelocity: .default, thenHoldForDuration: 2.6)
            wait(for: [shot], timeout: 4)
            let png = try XCTUnwrap(frame.withLock { $0 })
            let image = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            image.name = label
            image.lifetime = .keepAlways
            add(image)
            XCTAssertFalse(app.buttons["Cancel Reply"].exists)
        }
        let replyPoint = incoming.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        replyPoint.press(forDuration: 0.05, thenDragTo: replyPoint.withOffset(CGVector(dx: 90, dy: 0)))
        let cancel = app.buttons["Cancel Reply"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 3))
        keepScreenshot("Reply with opposite swipe", in: app)
        cancel.tap()
        let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.46, dy: 0.45))
        middle.press(forDuration: 0.02, thenDragTo: middle.withOffset(CGVector(dx: 8, dy: 290)),
                     withVelocity: .slow, thenHoldForDuration: 0.15)
        XCTAssertFalse(incoming.isHittable)
        keepScreenshot("Reading earlier messages", in: app)
        let start = middle.withOffset(CGVector(dx: 0, dy: 180))
        start.press(forDuration: 0.02, thenDragTo: start.withOffset(CGVector(dx: -12, dy: -365)),
                    withVelocity: .default, thenHoldForDuration: 0)
        XCTAssertTrue(incoming.isHittable)
        keepScreenshot("After one upward swipe", in: app)

        // Plain assistant prose is intentionally hidden during streaming.
        // Track a settled user bubble through the same drag instead.
        var update = answer
        update.isStreaming = true
        server.sendMessageUpdate(update, in: thread, isStreaming: true)
        XCTAssertTrue(incoming.waitForNonExistence(timeout: 5))
        XCTAssertTrue(outgoing.isHittable)
        middle.press(forDuration: 0.02, thenDragTo: middle.withOffset(CGVector(dx: -6, dy: 290)),
                     withVelocity: .slow, thenHoldForDuration: 0.15)
        XCTAssertFalse(outgoing.isHittable)
        start.press(forDuration: 0.02, thenDragTo: start.withOffset(CGVector(dx: 12, dy: -365)),
                    withVelocity: .default, thenHoldForDuration: 0)
        XCTAssertTrue(outgoing.isHittable)
        keepScreenshot("One upward swipe while streaming", in: app)
    }
}
