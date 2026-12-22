import CryptoKit
import RxCodeCore
import RxCodeSync
import UIKit
import Vision
import XCTest

extension MobileAgentConversationUITests {
    @MainActor
    func testImageStackSwipesWithoutOpeningPhoto() throws {
        continueAfterFailure = false
        let agent = AgentProfile(name: "Photo Review Agent")
        let session = SessionSummary(id: UUID().uuidString, projectId: agent.id, title: agent.name, updatedAt: .now,
                                     isPinned: false, isArchived: false, isStreaming: false)
        let photoSize = CGSize(width: 420, height: 1180)
        func photo(_ filename: String, endOfReply: Bool) -> ChatMessage {
            var message = ChatMessage(role: .assistant, isResponseComplete: endOfReply)
            message.attachmentPaths = [.init(name: filename, path: "/tmp/\(filename)", type: "image",
                                             width: Int(photoSize.width), height: Int(photoSize.height))]
            return message
        }
        let first = photo("First.png", endOfReply: false)
        let second = photo("Second.png", endOfReply: true)
        let messages = [
            ChatMessage(role: .user, content: "Show me both photos."),
            first,
            ChatMessage(role: .assistant, content: "Here are both options."),
            second,
        ]
        let fixtures = MockFixtures(projects: [], sessions: [session], branchBriefings: [], briefingPlans: [],
                                    briefingDocuments: [], threadSummaries: [], messagesBySession: [session.id: messages],
                                    agentHub: .init(agents: [.init(profile: agent, modelLabel: "Codex", primarySessionId: session.id)]))
        let server = MockRelayServer(fixtures: fixtures)
        try server.start()
        defer { server.stop() }

        let png = UIGraphicsImageRenderer(size: photoSize).pngData { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(origin: .zero, size: photoSize))
            UIColor.systemYellow.setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 260, y: 180, width: 100, height: 100))
            UIColor.systemIndigo.setFill()
            context.fill(CGRect(x: 0, y: 980, width: photoSize.width, height: 200))
        }
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", server.relayURL,
                               "-uitest-desktop-pubkey", server.desktopPublicKeyHex, "-flowcy.assistant.selection", agent.id.uuidString,
                               "-flowcy.appearance", "system", "-uitest-cached-photo", [first.id, second.id].map(\.uuidString).joined(separator: ",")]
        app.launchEnvironment["UITEST_PHOTO_PNG"] = png.base64EncodedString()
        app.launch()
        let agentTab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(agentTab.waitForExistence(timeout: 15))
        agentTab.tap()

        let count = app.buttons["agent-image-stack-count"]
        let stack = app.descendants(matching: .any)["agent-image-stack"].firstMatch
        XCTAssertTrue(stack.waitForExistence(timeout: 15))
        XCTAssertTrue(count.wait(for: \.label, toEqual: "1 of 2 images", timeout: 5))
        stack.swipeLeft()
        XCTAssertTrue(count.wait(for: \.label, toEqual: "2 of 2 images", timeout: 5))
        XCTAssertFalse(app.buttons["Done"].exists)

        stack.swipeRight()
        XCTAssertTrue(count.wait(for: \.label, toEqual: "1 of 2 images", timeout: 5))
        XCTAssertFalse(app.buttons["Done"].exists)
        stack.swipeLeft()
        XCTAssertTrue(count.wait(for: \.label, toEqual: "2 of 2 images", timeout: 5))
        keepScreenshot("Photo stack after swiping", in: app)

        stack.tap()
        let photoTitle = app.staticTexts["2 of 2"].firstMatch
        let detailPhoto = app.images["Second.png"].firstMatch
        XCTAssertTrue(photoTitle.waitForExistence(timeout: 5))
        XCTAssertTrue(detailPhoto.waitForExistence(timeout: 5))
        keepScreenshot("Selected photo detail after tapping", in: app)
        XCTAssertLessThan(detailPhoto.frame.minY, photoTitle.frame.minY)
        if UIDevice.current.userInterfaceIdiom == .phone {
            XCTAssertGreaterThanOrEqual(detailPhoto.frame.maxY, app.frame.maxY - 4)
        }
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.38, dy: 0.5))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.84, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(app.staticTexts["1 of 2"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        count.tap()
        XCTAssertTrue(app.navigationBars["2 Images"].waitForExistence(timeout: 5))
        let galleryPhotos = app.buttons.matching(identifier: "agent-image-gallery-cell")
        XCTAssertEqual(galleryPhotos.count, 2)
        galleryPhotos.firstMatch.tap()
        let back = app.buttons["agent-photo-gallery-back"]
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        let isPhone = UIDevice.current.userInterfaceIdiom == .phone
        defer { if isPhone { XCUIDevice.shared.orientation = .portrait } }
        if isPhone {
            XCUIDevice.shared.orientation = .landscapeRight
            let photo = app.images["First.png"].firstMatch
            let centered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                app.frame.width > app.frame.height && photo.exists &&
                    abs(photo.frame.midX - app.frame.midX) < 2 && abs(photo.frame.height - app.frame.height) < 2
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [centered], timeout: 5), .completed)
            XCTAssertGreaterThan(app.frame.width, app.frame.height)
            // An app-only screenshot can be cropped to the old bounds after rotation.
            let screenshot = XCUIScreen.main.screenshot()
            let attachment = XCTAttachment(screenshot: screenshot)
            attachment.name = "Landscape photo detail"
            attachment.lifetime = .keepAlways
            add(attachment)

            try assertPreviewBackground(screenshot, edgeInset: 0.025)
        }
        back.tap()
        XCTAssertTrue(app.navigationBars["2 Images"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testChatImageLinksOpenOnlyOnTap() throws {
        continueAfterFailure = false
        let fixture = try sentPhotoFixture()
        let server = MockRelayServer(fixtures: .standard())
        server.linkedPhoto = AgentAttachmentReference(photo: try XCTUnwrap(fixture.message.agentPhoto))
        let reply = ChatMessage(role: .assistant, content: """
            I saved the landscape in your Downloads folder.

            [View landscape](</Users/me/Downloads/Mountain study.png>)

            ![Original sketch](art/sketch.png)
            """, isResponseComplete: true)
        server.setMessages([ChatMessage(role: .user, content: "Show me the finished landscape."), reply], for: "sess-alpha-1")
        try server.start()
        defer { server.stop() }
        let endpoint = try server.serveEncryptedPhoto(fixture.ciphertext)
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-mock", "-uitest-relay-url", server.relayURL,
                               "-uitest-desktop-pubkey", server.desktopPublicKeyHex,
                               "-flowcy.appearance", "system", "-uitest-agent-photo-url", endpoint.absoluteString]
        app.launch()
        let r = MobileAppRobot(app: app)
        r.tap(r.projectsTab, "Projects")
        r.tap(app.buttons["project-row-A0000000-0000-0000-0000-000000000001"], "Project Alpha")
        r.tap(app.buttons["thread-row-sess-alpha-1"].firstMatch, "Alpha Thread One")
        let link = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "View landscape")).firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 12), app.debugDescription)
        XCTAssertFalse(app.buttons["Mountain study.png"].exists)
        XCTAssertFalse(app.otherElements["agent-image-loading"].exists)
        XCTAssertTrue(server.requestedImages.isEmpty)
        keepScreenshot("Chat image links", in: app)
        link.tap()
        let image = app.images["Mountain study.png"]
        XCTAssertTrue(image.waitForExistence(timeout: 10), app.debugDescription)
        let request = try XCTUnwrap(server.requestedImages.first)
        XCTAssertEqual(server.requestedImages.count, 1)
        XCTAssertEqual(request.sessionID, "sess-alpha-1")
        XCTAssertEqual(request.messageID, reply.id)
        XCTAssertEqual(request.path, "/Users/me/Downloads/Mountain study.png")
        XCTAssertEqual(request.isLinkPreview, true)
        keepScreenshot("Linked image preview", in: app)
        let initialWidth = image.frame.width
        image.doubleTap()
        XCTAssertGreaterThan(image.frame.width, initialWidth * 1.5)
        app.buttons["Done"].tap()
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        app.staticTexts["Original sketch"].tap()
        XCTAssertTrue(app.images["sketch.png"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(server.requestedImages.map(\.path), ["/Users/me/Downloads/Mountain study.png", "art/sketch.png"])
        app.buttons["Done"].tap()
    }

    @MainActor
    func testBrowserScreenshotOpensFromEncryptedChatAttachment() throws {
        continueAfterFailure = false
        let agent = AgentProfile(name: "Browser Agent")
        let session = SessionSummary(id: UUID().uuidString, projectId: agent.id, title: agent.name,
                                     updatedAt: .now, isPinned: false, isArchived: false)
        let path = "/browser-screenshots/Review.png"
        var message = ChatMessage(role: .assistant, content: "Review complete", isResponseComplete: true)
        message.isBrowserScreenshot = true
        message.attachmentPaths = [.init(name: "Browser screenshot", path: path, type: "image", width: 480, height: 270)]
        let fixtures = MockFixtures(projects: [], sessions: [session], branchBriefings: [], briefingPlans: [],
                                    briefingDocuments: [], threadSummaries: [],
                                    messagesBySession: [session.id: [ChatMessage(role: .user, content: "Capture the page."), message]],
                                    agentHub: .init(agents: [.init(profile: agent, modelLabel: "Codex", primarySessionId: session.id)]))
        let server = MockRelayServer(fixtures: fixtures)
        let png = UIGraphicsImageRenderer(size: CGSize(width: 480, height: 270)).pngData { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 480, height: 270))
            UIColor.white.setFill()
            context.fill(CGRect(x: 8, y: 8, width: 464, height: 254))
        }
        let key = SymmetricKey(size: .bits256)
        server.linkedPhoto = .init(ticket: "synthetic-screenshot", key: key.withUnsafeBytes { Data($0) },
                                   filename: "Review.png", size: png.count)
        try server.start()
        defer { server.stop() }
        let encrypted = try XCTUnwrap(AES.GCM.seal(png, using: key).combined)
        let endpoint = try server.serveEncryptedPhoto(encrypted)
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", server.relayURL,
                               "-uitest-desktop-pubkey", server.desktopPublicKeyHex,
                               "-flowcy.assistant.selection", agent.id.uuidString,
                               "-uitest-agent-photo-url", endpoint.absoluteString]
        app.launch()
        defer { app.terminate() }
        let tab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        let preview = app.buttons.matching(NSPredicate(format: "label == %@", "Review.png")).firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 15), app.debugDescription)
        // The iPad accessibility frame includes up to five extra horizontal points.
        // Check the 16:9 card height independently of the button's hit area.
        let frame = preview.frame
        let cardWidth: CGFloat = 240
        XCTAssertEqual(frame.height, cardWidth * 9 / 16, accuracy: 1)
        XCTAssertTrue((cardWidth...cardWidth + 5).contains(frame.width), "Unexpected preview frame \(frame)")
        let request = try XCTUnwrap(server.requestedImages.first)
        XCTAssertEqual(request.sessionID, session.id)
        XCTAssertEqual(request.messageID, message.id)
        XCTAssertEqual(request.path, path)
        XCTAssertNotEqual(request.isLinkPreview, true)
        preview.tap()
        XCTAssertTrue(app.images["Review.png"].waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        XCTAssertEqual(server.requestedImages.count, 1)
    }

    @MainActor
    func testAgentSentPhotoRendersFromEncryptedStorage() throws {
        continueAfterFailure = false
        let agent = AgentProfile(name: "Photo Review Agent")
        let session = SessionSummary(id: UUID().uuidString, projectId: agent.id, title: agent.name, updatedAt: .now,
                                     isPinned: false, isArchived: false, isStreaming: false)
        let fixture = try sentPhotoFixture()
        let photo = fixture.message
        let reference = try XCTUnwrap(photo.agentPhoto)
        let expired = AgentPhotoReference(ticket: "synthetic-expired", key: reference.key, filename: "Expired.webp",
                                          size: reference.size, expiresAt: .distantPast)
        let expiredMessage = ChatMessage(role: .assistant, isResponseComplete: true, agentPhoto: expired)
        let fixtures = MockFixtures(projects: [], sessions: [session], branchBriefings: [], briefingPlans: [],
                                    briefingDocuments: [], threadSummaries: [],
                                    messagesBySession: [session.id: [ChatMessage(role: .user, content: "Send me the mountain study.")]],
                                    agentHub: .init(agents: [.init(profile: agent, modelLabel: "Codex", primarySessionId: session.id)]))
        let server = MockRelayServer(fixtures: fixtures)
        try server.start()
        defer { server.stop() }
        let photoURL = try server.serveEncryptedPhoto(fixture.ciphertext)

        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", server.relayURL,
                               "-uitest-desktop-pubkey", server.desktopPublicKeyHex,
                               "-flowcy.assistant.selection", agent.id.uuidString,
                               "-flowcy.appearance", "system", "-uitest-agent-photo-url", photoURL.absoluteString]
        app.launch()
        let tab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        XCTAssertTrue(app.staticTexts["Send me the mountain study."].waitForExistence(timeout: 12))
        server.sendMessageUpdate(photo, in: session.id, kind: .messageAppended)

        let bubble = app.buttons["agent-sent-photo"]
        XCTAssertTrue(bubble.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertEqual(bubble.label, reference.filename)
        if !photo.content.isEmpty { XCTAssertTrue(app.staticTexts[photo.content].exists) }
        let sentScreenshot = XCTAttachment(screenshot: app.screenshot())
        sentScreenshot.name = "rxcode-agent-sent-photo"
        sentScreenshot.lifetime = .keepAlways
        add(sentScreenshot)

        bubble.tap()
        XCTAssertTrue(app.staticTexts[reference.filename].firstMatch.waitForExistence(timeout: 5))
        keepScreenshot("Single photo detail with glass title", in: app)
        if UIDevice.current.userInterfaceIdiom == .phone,
           ProcessInfo.processInfo.environment["RXCODE_SENT_PHOTO_FIXTURE"] == nil {
            try assertPreviewBackground(app.screenshot(), edgeInset: 0.2)
        }
        app.buttons["Done"].tap()
        XCTAssertTrue(bubble.waitForExistence(timeout: 5))

        server.sendMessageUpdate(expiredMessage, in: session.id, kind: .messageAppended)
        XCTAssertTrue(app.descendants(matching: .any)["agent-photo-expired"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons.matching(identifier: "agent-sent-photo").count, 1)
        let expiredScreenshot = XCTAttachment(screenshot: app.screenshot())
        expiredScreenshot.name = "rxcode-agent-photo-expired"
        expiredScreenshot.lifetime = .keepAlways
        add(expiredScreenshot)
    }

    private struct SentPhotoFixture: Decodable {
        let message: ChatMessage
        let ciphertext: Data
    }

    @MainActor
    private func sentPhotoFixture() throws -> SentPhotoFixture {
        // A desktop dispatch test can provide its exact emitted message and
        // encrypted storage bytes for a local cross-app verification run.
        if let encoded = ProcessInfo.processInfo.environment["RXCODE_SENT_PHOTO_FIXTURE"] {
            return try JSONDecoder().decode(SentPhotoFixture.self, from: XCTUnwrap(Data(base64Encoded: encoded)))
        }
        let sky = UIColor(red: 0.26, green: 0.55, blue: 0.82, alpha: 1)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 420, height: 264)).image { context in
            sky.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 420, height: 264))
            UIColor(red: 1, green: 0.83, blue: 0.49, alpha: 1).setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 310, y: 35, width: 60, height: 60))
            UIColor(red: 0.27, green: 0.37, blue: 0.58, alpha: 1).setFill()
            let peaks = UIBezierPath()
            peaks.move(to: CGPoint(x: 0, y: 206))
            peaks.addLine(to: CGPoint(x: 128, y: 77))
            peaks.addLine(to: CGPoint(x: 240, y: 190))
            peaks.addLine(to: CGPoint(x: 308, y: 118))
            peaks.addLine(to: CGPoint(x: 420, y: 206))
            peaks.addLine(to: CGPoint(x: 420, y: 264))
            peaks.addLine(to: CGPoint(x: 0, y: 264))
            peaks.close()
            peaks.fill()
            UIColor(red: 0.14, green: 0.39, blue: 0.40, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 207, width: 420, height: 57))
        }
        let webp = try XCTUnwrap(WebPEncoder.encode(try XCTUnwrap(image.cgImage)))
        let key = SymmetricKey(size: .bits256)
        let ciphertext = try XCTUnwrap(AES.GCM.seal(webp, using: key).combined)
        let reference = AgentPhotoReference(ticket: "synthetic-photo", key: key.withUnsafeBytes { Data($0) },
                                            filename: "Mountain study.webp", size: webp.count,
                                            expiresAt: .now.addingTimeInterval(7 * 24 * 60 * 60))
        let photo = ChatMessage(role: .assistant, content: "Here’s the mountain study.", isResponseComplete: true, agentPhoto: reference)
        return SentPhotoFixture(message: photo, ciphertext: ciphertext)
    }
}
