import RxCodeCore
import RxCodeSync
import UIKit
import XCTest

final class MobileAgentScreenUITests: XCTestCase {
    @MainActor
    func testWatchCodexFromActiveThread() throws {
        XCUIDevice.shared.orientation = .portrait
        // Use the opposite app theme to catch a preview that ignores the app's appearance setting.
        let useDarkTheme = XCUIDevice.shared.appearance != .dark
        let session = try UITestRunner.launch(.phone, on: self, additionalLaunchArguments: [
            "-flowcy.appearance", useDarkTheme ? "dark" : "light"
        ])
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
        XCTAssertEqual(start.adaptiveResolution, start.maxDimension == nil)
        XCTAssertNotNil(start.framesPerSecond)
        XCTAssertNil(start.displayID)
        let id = UUID()
        let status = ScreenShareStatePayload(sessionID: id, status: .active, captureMaxDimension: 1280,
                                             targetFramesPerSecond: 4, viewerID: start.viewerID)
        for seq in [UInt64(1), 2] {
            server.sendScreenState(status, frame: makeFrame(sessionID: id, seq: seq, displayID: 0), refreshStaticFrame: seq == 2)
            waitUntil { server.receivedScreenFrameAcks.contains { $0.sessionID == id && $0.seq == seq } }
        }
        r.assertExists(r.app.images["Mac Screen"], "preview frame")
        XCTAssertFalse(r.app.buttons["Control"].exists)
        XCTAssertFalse(r.app.buttons["Wake Screen"].exists)
        XCTAssertFalse(r.app.buttons["Choose Display"].exists)
        XCTAssertFalse(server.receivedScreenRequests.contains { $0.action == .start })
        let screenshot = r.app.screenshot()
        let viewer = XCTAttachment(screenshot: screenshot)
        viewer.name = "Following Codex"
        viewer.lifetime = .keepAlways
        add(viewer)
        try assertPreviewBackground(screenshot, edgeInset: 0.2, expectsDark: useDarkTheme)
        let quality = r.app.buttons["Stream Quality"]
        r.tap(quality, "open Codex stream quality")
        r.assertExists(r.app.buttons["remote-frame-rate-30"], "Smooth")
        let choices = XCTAttachment(screenshot: r.app.screenshot())
        choices.name = "Codex stream quality"
        choices.lifetime = .keepAlways
        add(choices)
        r.tap(r.app.buttons["1440p"], "select 1440p")
        waitUntil {
            server.receivedScreenRequests.contains {
                $0.action == .setResolution && $0.sessionID == id && $0.framesPerSecond == start.framesPerSecond && $0.maxDimension == 2560
            }
        }
        r.tap(quality, "change frame rate")
        r.tap(r.app.buttons["remote-frame-rate-30"], "switch to Smooth")
        waitUntil {
            server.receivedScreenRequests.contains {
                $0.action == .setResolution && $0.sessionID == id && $0.framesPerSecond == 30 && $0.maxDimension == 2560
            }
        }
        XCTAssertFalse(server.receivedScreenRequests.contains { [.start, .selectDisplay, .requestControl].contains($0.action) })
        r.tap(r.app.buttons["Close Mac Screen"], "close preview")
        waitUntil { server.receivedScreenRequests.contains { $0.action == .stop && $0.sessionID == id } }
        server.sendComputerUseStatus(nil, in: "sess-alpha-1")
        r.assertDisappears(button, "completed turn")
    }

    @MainActor
    func testScreenSharingFromPairedComputersAndWorkspace() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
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
                               "-uitest-second-desktop-relay", studio.relayURL, "-flowcy.appearance", "system"]
        app.launch()
        let remote = app.buttons["flowcy-remote-menu"].firstMatch
        XCTAssertTrue(remote.waitForExistence(timeout: 15))
        remote.tap()
        app.buttons["Manage Paired Runtimes"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Paired Runtimes"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["view-paired-mac-screen-Studio Mac"].exists)
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Paired Runtimes"].waitForNonExistence(timeout: 5))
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
        XCTAssertFalse(app.buttons["Wake Screen"].exists)
        let screenshot = app.screenshot()
        let preview = XCTAttachment(screenshot: screenshot)
        preview.name = "View Mac Screen"
        preview.lifetime = .keepAlways
        add(preview)
        try assertPreviewBackground(screenshot, edgeInset: 0.2)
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
    func testLiveBrowserIsReadOnlyAndResumesWithFreshSubscription() throws {
        continueAfterFailure = false
        let profile = AgentProfile(name: "Browser Agent")
        let session = SessionSummary(id: UUID().uuidString, projectId: profile.id, title: profile.name,
                                     updatedAt: .now, isPinned: false, isArchived: false)
        var hub = AgentHubSnapshot(workspaceID: "test-workspace", agents: [
            .init(profile: profile, modelLabel: "Codex", primarySessionId: session.id)
        ])
        hub.supportsLiveBrowser = true
        let fixtures = MockFixtures(projects: [], sessions: [session], branchBriefings: [], briefingPlans: [],
                                    briefingDocuments: [], threadSummaries: [], messagesBySession: [session.id: []],
                                    agentHub: hub)
        let server = MockRelayServer(fixtures: fixtures)
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", server.relayURL,
                               "-uitest-desktop-pubkey", server.desktopPublicKeyHex,
                               "-flowcy.assistant.selection", profile.id.uuidString]
        app.launch()
        defer { app.terminate() }
        let tab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        app.buttons["agent-actions-menu"].tap()
        app.buttons["agent-live-browser"].tap()
        waitUntil { server.receivedBrowserRequests.contains { $0.action == .start } }
        let first = try XCTUnwrap(server.receivedBrowserRequests.first?.subscription)
        XCTAssertEqual(first.threadID, session.id)
        XCTAssertEqual(first.agentID, profile.id)
        XCTAssertEqual(first.workspaceID, "test-workspace")
        let browser = UUID(), tabID = UUID()
        let image = makeFrame(sessionID: browser, seq: 1, displayID: 0).jpeg
        func send(_ viewer: BrowserSubscription, _ number: UInt64, title: String) {
            let frame = BrowserFrame(sessionID: browser, tabID: tabID, pageRevision: 1, frameNumber: number,
                                     title: title, image: image, marker: .init(x: 0.7, y: 0.45, kind: .scrollDown))
            server.sendBrowserUpdate(.init(subscriptionID: viewer.id, frame: frame))
        }
        send(first, 1, title: "Original page")
        waitUntil { server.receivedBrowserRequests.contains { $0.action == .acknowledge(1) } }
        XCTAssertTrue(app.images["Original page"].waitForExistence(timeout: 5))
        app.buttons["Pause"].tap()
        waitUntil { server.receivedBrowserRequests.contains { $0.subscription == first && $0.action == .stop } }
        XCTAssertTrue(app.images["Original page"].exists)
        app.buttons["Resume"].tap()
        waitUntil { server.receivedBrowserRequests.contains { $0.action == .start && $0.subscription.id != first.id } }
        let second = try XCTUnwrap(server.receivedBrowserRequests.last { $0.action == .start }?.subscription)
        send(first, 10, title: "Delayed page")
        send(second, 2, title: "Fresh page")
        XCTAssertTrue(app.images["Fresh page"].waitForExistence(timeout: 5))
        app.navigationBars["Live Browser"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.collectionViews["agent-actions-list"].waitForExistence(timeout: 5))
        waitUntil { server.receivedBrowserRequests.contains { $0.subscription == second && $0.action == .stop } }
        XCTAssertFalse(server.receivedBrowserRequests.contains { $0.action == .acknowledge(10) })
        XCTAssertTrue(server.receivedScreenRequests.isEmpty)
        XCTAssertTrue(server.receivedScreenInputs.isEmpty)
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
    private func openScreenViewer() throws -> (XCUIApplication, MockRelayServer) {
        continueAfterFailure = false
        let profile = AgentProfile(name: "Screen Test Agent")
        var fixtures = MockFixtures.standard()
        fixtures.agentHub = AgentHubSnapshot(agents: [AgentHubAgent(profile: profile, modelLabel: "Codex")],
                                             remoteAccess: .init(allowsViewing: true, allowsControl: true))
        let server = MockRelayServer(fixtures: fixtures)
        try server.start()
        addTeardownBlock { server.stop() }
        XCUIDevice.shared.orientation = .portrait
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
        // Compact iPads move the agent button into overflow in portrait.
        if !actions.waitForExistence(timeout: 2), app.buttons["TopOverflowBarButtonItem"].exists {
            XCUIDevice.shared.orientation = .landscapeLeft
        }
        actions.tap()
        app.buttons["agent-remoteDesktop"].tap()
        waitUntil { server.receivedScreenRequests.contains { $0.action == .start } }
        XCUIDevice.shared.orientation = .portrait
        return (app, server)
    }

    @MainActor
    func testWakeScreenBeforeFirstFrame() throws {
        let (app, server) = try openScreenViewer()
        let sessionID = UUID()
        let displays = [
            ScreenShareDisplay(id: 1, name: "Built-in", width: 1512, height: 982),
            ScreenShareDisplay(id: 2, name: "Studio Display", width: 2560, height: 1440)
        ]
        let frame = makeFrame(sessionID: sessionID, seq: 1, displayID: 1)
        let active = ScreenShareStatePayload(sessionID: sessionID, status: .active, canWakeScreen: true,
                                             displays: displays, activeDisplayID: 1,
                                             captureMaxDimension: 1280, targetFramesPerSecond: 4)
        server.sendScreenState(.init(sessionID: sessionID, status: .active, canWakeScreen: true))
        let wake = app.buttons["Wake Screen"]
        XCTAssertTrue(wake.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["No Active Display"].exists)
        let sleeping = XCTAttachment(screenshot: app.screenshot())
        sleeping.name = "Sleeping display"
        sleeping.lifetime = .keepAlways
        add(sleeping)
        wake.tap()
        waitUntil { server.receivedScreenRequests.contains { $0.action == .wakeScreen && $0.sessionID == sessionID } }
        XCTAssertFalse(server.receivedScreenRequests.contains { $0.action == .requestControl })
        XCTAssertTrue(server.receivedScreenInputs.isEmpty)
        server.sendScreenState(.init(sessionID: sessionID, status: .active, canWakeScreen: true,
                                     message: "macOS couldn’t wake the display."))
        let alert = app.alerts["Screen Sharing"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["OK"].tap()
        wake.tap()
        waitUntil { server.receivedScreenRequests.filter { $0.action == .wakeScreen }.count == 2 }
        server.sendScreenState(active, frame: frame)
        XCTAssertTrue(app.images["Mac Screen"].waitForExistence(timeout: 5))
        XCTAssertTrue(wake.isHittable)
        XCTAssertLessThanOrEqual(app.buttons["Control"].frame.height, wake.frame.height + 4)
        let toolbar = XCTAttachment(screenshot: app.screenshot())
        toolbar.name = "Wake Screen toolbar"
        toolbar.lifetime = .keepAlways
        add(toolbar)
        server.sendScreenState(.init(sessionID: sessionID, status: .active, canWakeScreen: false,
                                     displays: displays, activeDisplayID: 1))
        XCTAssertTrue(wake.waitForNonExistence(timeout: 5))
        app.buttons["Close Mac Screen"].tap()
        waitUntil { server.receivedScreenRequests.contains { $0.action == .stop && $0.sessionID == sessionID } }
    }

    @MainActor
    func testFullScreenViewerForwardsKeyboardAndPointerInput() throws {
        defer { XCUIDevice.shared.orientation = .portrait }
        let (app, server) = try openScreenViewer()
        let actions = app.buttons["agent-actions-menu"]
        let sessionID = UUID()
        let displays = [
            ScreenShareDisplay(id: 1, name: "Built-in", width: 1512, height: 982),
            ScreenShareDisplay(id: 2, name: "Studio Display", width: 2560, height: 1440)
        ]
        let frame = makeFrame(sessionID: sessionID, seq: 1, displayID: 1)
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
