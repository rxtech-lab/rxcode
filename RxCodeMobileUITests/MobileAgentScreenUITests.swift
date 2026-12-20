import RxCodeCore
import RxCodeSync
import UIKit
import XCTest

final class MobileAgentScreenUITests: XCTestCase {
    @MainActor
    func testWatchCodexFromActiveThread() throws {
        let session = try UITestRunner.launch(.phone, on: self)
        let r = session.robot
        let server = session.server
        r.tap(r.projectsTab, "Projects tab")
        r.tap(r.app.buttons["project-row-A0000000-0000-0000-0000-000000000001"], "Project Alpha")
        r.tap(r.app.buttons["thread-row-sess-alpha-1"].firstMatch, "Alpha Thread One")
        r.assertExists(r.chatScreen, "chat screen")
        let button = r.app.buttons["watch-codex"]
        XCTAssertFalse(button.exists)
        let streamID = UUID()
        server.sendComputerUseStatus(streamID, in: "sess-alpha-1")
        r.assertExists(button, "Watch Codex")
        let chat = XCTAttachment(screenshot: r.app.screenshot())
        chat.name = "Watch Codex"
        chat.lifetime = .keepAlways
        add(chat)
        r.tap(button, "open preview")
        waitUntil { server.receivedScreenRequests.contains { $0.action == .startComputerUse } }
        let start = try XCTUnwrap(server.receivedScreenRequests.first)
        XCTAssertEqual(start.computerUseStreamID, streamID)
        let id = UUID()
        let status = ScreenShareStatePayload(sessionID: id, status: .active, viewerID: start.viewerID)
        for seq in [UInt64(1), 2] {
            server.sendScreenState(status, frame: makeFrame(sessionID: id, seq: seq, displayID: 0))
            waitUntil { server.receivedScreenFrameAcks.contains { $0.sessionID == id && $0.seq == seq } }
        }
        r.assertExists(r.app.images["Mac Screen"], "preview frame")
        XCTAssertFalse(r.app.buttons["Control"].exists)
        XCTAssertFalse(r.app.buttons["Choose Display"].exists)
        XCTAssertFalse(server.receivedScreenRequests.contains { $0.action == .start })
        let viewer = XCTAttachment(screenshot: r.app.screenshot())
        viewer.name = "Following Codex"
        viewer.lifetime = .keepAlways
        add(viewer)
        r.tap(r.app.buttons["Close Mac Screen"], "close preview")
        waitUntil { server.receivedScreenRequests.contains { $0.action == .stop && $0.sessionID == id } }
        server.sendComputerUseStatus(nil, in: "sess-alpha-1")
        r.assertDisappears(button, "completed turn")
    }

    @MainActor
    func testScreenSharingFromPairedComputersAndWorkspace() throws {
        continueAfterFailure = false
        var fixtures = MockFixtures.standard()
        fixtures.agentHub = AgentHubSnapshot(remoteAccess: .init(allowsViewing: true, allowsControl: false))
        let desk = MockRelayServer(fixtures: fixtures)
        let studio = MockRelayServer(fixtures: fixtures, desktopKeyByte: 0x63)
        try desk.start()
        defer { desk.stop() }
        try studio.start()
        defer { studio.stop() }

        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", desk.relayURL,
                               "-uitest-desktop-pubkey", desk.desktopPublicKeyHex,
                               "-uitest-second-desktop-pubkey", studio.desktopPublicKeyHex,
                               "-uitest-second-desktop-relay", studio.relayURL]
        app.launch()
        let remote = app.buttons["flowcy-remote-menu"].firstMatch
        XCTAssertTrue(remote.waitForExistence(timeout: 15))
        remote.tap()
        app.buttons["Manage Paired Computers"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Paired Computers"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["view-paired-mac-screen-Studio Mac"].exists)
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Paired Computers"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(studio.receivedScreenRequests.isEmpty)

        remote.tap()
        app.buttons["Studio Mac"].firstMatch.tap()
        let actions = app.buttons["workspace-mac-actions"].firstMatch
        XCTAssertTrue(actions.waitForExistence(timeout: 15))
        let share = app.buttons["View Mac Screen"].firstMatch
        XCTAssertFalse(share.exists)
        let workspace = XCTAttachment(screenshot: app.screenshot())
        workspace.name = "Paired Mac Workspace"
        workspace.lifetime = .keepAlways
        add(workspace)
        actions.tap()
        XCTAssertTrue(share.waitForExistence(timeout: 5))
        let menu = XCTAttachment(screenshot: app.screenshot())
        menu.name = "Mac Actions"
        menu.lifetime = .keepAlways
        add(menu)
        share.tap()
        waitUntil(timeout: 15) { studio.receivedScreenRequests.contains { $0.action == .start } }
        XCTAssertTrue(desk.receivedScreenRequests.isEmpty)
        let session = UUID()
        studio.sendScreenState(.init(sessionID: session, status: .active),
                               frame: makeFrame(sessionID: session, seq: 1, displayID: 1))
        XCTAssertTrue(app.images["Mac Screen"].waitForExistence(timeout: 5))
        app.buttons["Close Mac Screen"].tap()
        waitUntil { studio.receivedScreenRequests.contains { $0.action == .stop && $0.sessionID == session } }
        XCTAssertTrue(actions.waitForExistence(timeout: 5))
        actions.tap()
        share.tap()
        waitUntil { studio.receivedScreenRequests.filter { $0.action == .start }.count == 2 }
        studio.sendScreenState(.init(sessionID: nil, status: .denied, message: "Enable screen sharing on the Mac."))
        XCTAssertTrue(app.staticTexts["Screen Unavailable"].waitForExistence(timeout: 5))
        app.buttons["Close Mac Screen"].tap()
        XCTAssertTrue(actions.waitForExistence(timeout: 5))
        actions.tap()
        app.buttons["Close Workspace"].firstMatch.tap()
        XCTAssertTrue(remote.waitForExistence(timeout: 5))
        XCTAssertFalse(studio.receivedScreenRequests.contains { $0.action == .requestControl })
    }

    @MainActor
    func testViewerRecoversWhenRelayLosesStartReply() throws {
        continueAfterFailure = false
        let profile = AgentProfile(name: "Remote Mac")
        var fixtures = MockFixtures.standard()
        fixtures.agentHub = AgentHubSnapshot(agents: [AgentHubAgent(profile: profile, modelLabel: "Codex")],
                                             remoteAccess: .init(allowsViewing: true, allowsControl: false))
        let server = MockRelayServer(fixtures: fixtures)
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", server.relayURL,
                               "-uitest-desktop-pubkey", server.desktopPublicKeyHex]
        app.launch()
        let agentTab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(agentTab.waitForExistence(timeout: 15))
        agentTab.tap()
        XCTAssertTrue(app.buttons[profile.name].waitForExistence(timeout: 10))
        app.buttons[profile.name].tap()
        app.buttons["agent-actions-menu"].tap()
        app.buttons["agent-remoteDesktop"].tap()

        // Drop the first reply. A new start must refer to the same viewer.
        waitUntil(timeout: 12) { server.receivedScreenRequests.filter { $0.action == .start }.count >= 2 }
        let starts = server.receivedScreenRequests.filter { $0.action == .start }
        let viewer = try XCTUnwrap(starts.first?.viewerID)
        XCTAssertTrue(starts.allSatisfy { $0.viewerID == viewer })
        let session = UUID()
        server.sendScreenState(.init(sessionID: UUID(), status: .active, viewerID: UUID()))
        server.sendScreenState(.init(sessionID: session, status: .active, activeDisplayID: 1, viewerID: viewer),
                               frame: makeFrame(sessionID: session, seq: 1, displayID: 1))
        XCTAssertTrue(app.images["Mac Screen"].waitForExistence(timeout: 5))
        waitUntil { server.receivedScreenFrameAcks.contains { $0.sessionID == session } }
        waitUntil { server.receivedScreenRequests.contains { $0.action == .keepAlive && $0.sessionID == session } }

        // Simulate a network outage long enough for the Mac to expire capture.
        waitUntil(timeout: 22) {
            server.receivedScreenRequests.contains { $0.action == .start && $0.viewerID != viewer }
        }
        let retry = try XCTUnwrap(server.receivedScreenRequests.last { $0.action == .start })
        XCTAssertEqual(retry.displayID, 1)
        XCTAssertEqual(retry.framesPerSecond, starts.first?.framesPerSecond)
        let replacement = try XCTUnwrap(retry.viewerID)
        let resumed = UUID()
        server.sendScreenState(.init(sessionID: session, status: .stopped, viewerID: viewer))
        server.sendScreenState(.init(sessionID: resumed, status: .active, viewerID: replacement),
                               frame: makeFrame(sessionID: resumed, seq: 1, displayID: 1))
        waitUntil { server.receivedScreenFrameAcks.contains { $0.sessionID == resumed && $0.seq == 1 } }
        XCTAssertTrue(app.images["Mac Screen"].waitForExistence(timeout: 5))
        XCTAssertFalse(server.receivedScreenRequests.contains { $0.action == .requestControl })
        app.buttons["Close Mac Screen"].tap()
        waitUntil { server.receivedScreenRequests.contains { $0.action == .stop && $0.sessionID == resumed } }
    }

    @MainActor
    func testFullScreenViewerForwardsKeyboardAndPointerInput() throws {
        continueAfterFailure = false
        let profile = AgentProfile(name: "Screen Test Agent")
        var fixtures = MockFixtures.standard()
        fixtures.agentHub = AgentHubSnapshot(agents: [AgentHubAgent(profile: profile, modelLabel: "Codex")],
                                             remoteAccess: .init(allowsViewing: true, allowsControl: true))
        let server = MockRelayServer(fixtures: fixtures)
        try server.start()
        defer { server.stop() }
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", server.relayURL,
                               "-uitest-desktop-pubkey", server.desktopPublicKeyHex]
        app.launch()
        let agentTab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(agentTab.waitForExistence(timeout: 15))
        agentTab.tap()
        XCTAssertTrue(app.buttons[profile.name].waitForExistence(timeout: 10))
        app.buttons[profile.name].tap()
        let actions = app.buttons["agent-actions-menu"]
        actions.tap()
        app.buttons["agent-remoteDesktop"].tap()

        let sessionID = UUID()
        let displays = [
            ScreenShareDisplay(id: 1, name: "Built-in", width: 1512, height: 982),
            ScreenShareDisplay(id: 2, name: "Studio Display", width: 2560, height: 1440)
        ]
        let frame = makeFrame(sessionID: sessionID, seq: 1, displayID: 1)
        waitUntil { server.receivedScreenRequests.contains { $0.action == .start } }
        server.sendScreenState(.init(sessionID: sessionID, status: .active, displays: displays, activeDisplayID: 1,
                                     captureMaxDimension: 1280, targetFramesPerSecond: 4), frame: frame, refreshStaticFrame: true)
        let viewer = app.descendants(matching: .any)["remote-mac-viewer"].firstMatch
        let display = viewer.images["Mac Screen"]
        XCTAssertTrue(display.waitForExistence(timeout: 5))
        XCTAssertEqual(display.frame.width, app.frame.width, accuracy: 2)
        XCTAssertFalse(viewer.navigationBars.firstMatch.exists)
        XCTAssertFalse(actions.isHittable)
        let keyboard = app.keyboards.firstMatch
        XCTAssertFalse(keyboard.exists)
        display.tap()
        let fittedHeight = display.frame.height
        display.pinch(withScale: 4, velocity: 3)
        waitUntil { display.frame.height > fittedHeight * 1.25 }
        display.pinch(withScale: 0.15, velocity: -2)
        waitUntil { abs(display.frame.height - fittedHeight) <= 2 }
        display.pinch(withScale: 4, velocity: 3)
        waitUntil { display.frame.height > fittedHeight * 1.25 }

        app.buttons["Stream Quality"].tap()
        let resolutionPicker = XCTAttachment(screenshot: app.screenshot())
        resolutionPicker.name = "Stream resolution choices"
        resolutionPicker.lifetime = .keepAlways
        add(resolutionPicker)
        app.buttons["4K"].tap()
        waitUntil {
            server.receivedScreenRequests.contains {
                $0.action == .setResolution && $0.sessionID == sessionID && $0.maxDimension == 3840 && $0.adaptiveResolution == false
            }
        }
        app.buttons["Stream Quality"].tap()
        app.buttons["Auto"].tap()
        waitUntil {
            server.receivedScreenRequests.contains {
                $0.action == .setResolution && $0.sessionID == sessionID && $0.adaptiveResolution == true
            }
        }
        for fps in [30, 4] {
            app.buttons["Stream Quality"].tap()
            app.buttons["remote-frame-rate-\(fps)"].tap()
            waitUntil {
                server.receivedScreenRequests.last(where: { $0.action == .setResolution })?.framesPerSecond == Double(fps)
            }
        }
        app.buttons["Choose Display"].tap()
        let displayPicker = XCTAttachment(screenshot: app.screenshot())
        displayPicker.name = "Display choices"
        displayPicker.lifetime = .keepAlways
        add(displayPicker)
        app.staticTexts["Studio Display"].tap()
        waitUntil {
            server.receivedScreenRequests.contains { $0.action == .selectDisplay && $0.sessionID == sessionID && $0.displayID == 2 }
        }
        let selected = ScreenShareStatePayload(sessionID: sessionID, status: .active, displays: displays, activeDisplayID: 2)
        // Leave room between checkpoints for static-screen refreshes.
        server.sendScreenState(selected, frame: makeFrame(sessionID: sessionID, seq: 100, displayID: 1))
        XCTAssertTrue(display.waitForNonExistence(timeout: 5))
        server.sendScreenState(selected, frame: makeFrame(sessionID: sessionID, seq: 101, displayID: 2), refreshStaticFrame: true)
        XCTAssertTrue(display.waitForExistence(timeout: 5))
        waitUntil { abs(display.frame.height - fittedHeight) <= 2 }

        app.buttons["Control"].tap()
        waitUntil { server.receivedScreenRequests.contains { $0.action == .requestControl && $0.sessionID == sessionID } }
        server.sendScreenState(.init(sessionID: sessionID, status: .active, controlGranted: true, displays: displays, activeDisplayID: 2))
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        // A fresh iPhone shows the system's QuickPath tutorial over the keys.
        let continueButton = app.buttons["Continue"].firstMatch
        if continueButton.waitForExistence(timeout: 3), continueButton.isHittable {
            continueButton.tap()
            XCTAssertTrue(continueButton.waitForNonExistence(timeout: 5))
        }
        XCTAssertFalse(viewer.textFields.firstMatch.exists)
        XCTAssertFalse(viewer.buttons["Type"].exists)
        for label in ["r", "x", "delete", "return"] {
            let key = keyboard.descendants(matching: .any)
                .matching(NSPredicate(format: "label ==[c] %@ OR identifier ==[c] %@", label, label)).firstMatch
            XCTAssertTrue(key.waitForExistence(timeout: 5), "Missing \(label) in \(keyboard.debugDescription)")
            key.tap()
        }
        waitUntil { server.receivedScreenInputs.count == 4 }
        let typing = XCTAttachment(screenshot: app.screenshot())
        typing.name = "Remote keyboard in portrait"
        typing.lifetime = .keepAlways
        add(typing)
        app.buttons["Hide Keyboard"].tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))

        let release = viewer.buttons["Release"]
        let showKeyboard = viewer.buttons["Show Keyboard"]
        XCTAssertGreaterThan(release.frame.midY, viewer.frame.midY)
        XCTAssertEqual(showKeyboard.frame.midY, release.frame.midY, accuracy: 2)

        display.pinch(withScale: 4, velocity: 3)
        let center = viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.tap()
        waitUntil { server.receivedScreenInputs.count == 5 }
        let beforePan = try XCTUnwrap(server.receivedScreenInputs.last?.x)
        let end = center.withOffset(CGVector(dx: -app.frame.width / 4, dy: 0))
        center.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        center.tap()
        waitUntil { server.receivedScreenInputs.count == 6 }
        let afterPan = try XCTUnwrap(server.receivedScreenInputs.last?.x)
        XCTAssertGreaterThan(afterPan, beforePan + 0.04)
        display.pinch(withScale: 0.15, velocity: -2)
        waitUntil { abs(display.frame.height - fittedHeight) <= 2 }

        let keepAlivesBeforeRotation = server.receivedScreenRequests.filter { $0.action == .keepAlive && $0.sessionID == sessionID }.count
        XCUIDevice.shared.orientation = .landscapeLeft
        let fittedWidth = min(app.frame.width, app.frame.height * 1.6)
        let resized = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            abs(display.frame.width - fittedWidth) <= 2
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [resized], timeout: 5), .completed)
        XCTAssertEqual(display.frame.height, fittedWidth / 1.6, accuracy: 2)
        server.sendScreenState(.init(sessionID: sessionID, status: .active, controlGranted: true,
                                     displays: displays, activeDisplayID: 2),
                               frame: makeFrame(sessionID: sessionID, seq: 200, displayID: 2), refreshStaticFrame: true)
        waitUntil { server.receivedScreenFrameAcks.contains { $0.sessionID == sessionID && $0.seq == 200 } }
        waitUntil(timeout: 8) {
            server.receivedScreenRequests.filter { $0.action == .keepAlive && $0.sessionID == sessionID }.count > keepAlivesBeforeRotation
        }
        XCTAssertEqual(server.receivedScreenRequests.filter { $0.action == .start }.count, 1)
        XCTAssertFalse(server.receivedScreenRequests.contains { $0.action == .stop })
        display.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.6)).tap()
        waitUntil { server.receivedScreenInputs.count == 7 }
        let inputs = server.receivedScreenInputs
        XCTAssertEqual(inputs.map(\.seq), [1, 2, 3, 4, 5, 6, 7])
        XCTAssertTrue(inputs.allSatisfy { $0.sessionID == sessionID && $0.displayID == 2 && $0.isWellFormed })
        XCTAssertEqual(inputs.map(\.kind), [.text, .text, .key, .key, .click, .click, .click])
        XCTAssertEqual(inputs.compactMap(\.text), ["r", "x"])
        XCTAssertEqual(inputs.compactMap(\.key), ["delete", "return"])
        XCTAssertEqual(try XCTUnwrap(inputs.last?.x), 0.25, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(inputs.last?.y), 0.6, accuracy: 0.01)

        app.buttons["Show Keyboard"].tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(display.frame.maxY, keyboard.frame.minY + 2)
        XCTAssertLessThanOrEqual(release.frame.maxY, keyboard.frame.minY + 2)
        release.tap()
        waitUntil { server.receivedScreenRequests.contains { $0.action == .releaseControl && $0.sessionID == sessionID } }
        server.sendScreenState(.init(sessionID: sessionID, status: .active))
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Show Keyboard"].exists)
        app.buttons["Close Mac Screen"].tap()
        XCTAssertTrue(actions.waitForExistence(timeout: 5))
        waitUntil { server.receivedScreenRequests.contains { $0.action == .stop && $0.sessionID == sessionID } }
        XCTAssertEqual(server.receivedScreenRequests.filter { $0.action == .stop }.count, 1)
    }

    @MainActor
    private func makeFrame(sessionID: UUID, seq: UInt64, displayID: UInt32) -> ScreenFramePayload {
        let size = CGSize(width: 320, height: 200)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let jpeg = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.8) { context in
            UIColor.systemIndigo.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            if displayID == 0 {
                let label = "Test frame \(seq)" as NSString
                let style: [NSAttributedString.Key: Any] = [.font: UIFont.monospacedSystemFont(ofSize: 18, weight: .medium),
                                                           .foregroundColor: UIColor.white]
                let bounds = label.size(withAttributes: style)
                label.draw(at: CGPoint(x: (size.width - bounds.width) / 2, y: (size.height - bounds.height) / 2),
                           withAttributes: style)
            }
        }
        return ScreenFramePayload(sessionID: sessionID, seq: seq, displayID: displayID, jpeg: jpeg, width: 320, height: 200)
    }

    private func waitUntil(timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line, _ condition: @escaping @Sendable () -> Bool) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: timeout), .completed, file: file, line: line)
    }
}
