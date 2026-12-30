import AppKit
import Testing
@testable import RxCode
import RxCodeCore

@MainActor
struct AgentMenuBarPresentationTests {
    @Test("The status badge stays free of subviews as unread counts change")
    func badgeRendering() {
        let badge = AgentMenuBarBadgeView(frame: .zero)
        #expect(badge.isHidden)
        #expect(badge.subviews.isEmpty)

        badge.setCount(1)
        #expect(!badge.isHidden)
        #expect(badge.subviews.isEmpty)
        #expect(badge.hitTest(NSPoint(x: 5, y: 5)) == nil)
        let singleDigit = badge.frame.size
        #expect(singleDigit.width == singleDigit.height)

        badge.setCount(99)
        let twoDigits = badge.frame.width
        #expect(twoDigits > singleDigit.width)
        badge.setCount(100)
        let capped = badge.frame.size
        #expect(capped.width > twoDigits)
        badge.setCount(101)
        #expect(badge.frame.size == capped)

        badge.setCount(0)
        #expect(badge.isHidden)
        #expect(badge.subviews.isEmpty)
        badge.setCount(1)
        #expect(!badge.isHidden)
        #expect(badge.frame.size == singleDigit)
    }

    @Test("Unread previews stay with their agent and clear with the badge")
    func unreadPreviews() {
        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let first = AgentProfile(name: "Atlas")
        let second = AgentProfile(name: "Bello")
        app.agentProfiles = [first, second]
        app.allSessionSummaries = app.agentProfiles.map { agent in
            ChatSession.Summary(id: agent.id.uuidString, projectId: agent.id, title: agent.displayName,
                                createdAt: .now, updatedAt: .now, isPinned: false, agentProvider: .codex)
        }
        let firstID = first.id.uuidString
        let secondID = second.id.uuidString
        app.updateState(firstID) {
            $0.messages = [
                ChatMessage(role: .assistant, content: "First reply\n\nLatest reply"),
                ChatMessage(role: .user, content: "A later user message")
            ]
        }
        app.updateState(secondID) {
            var photo = ChatMessage(role: .assistant)
            photo.attachmentPaths = [AttachmentInfo(name: "Example.png", path: "Example.png", type: "image")]
            $0.messages = [photo]
        }
        app.recordUnreadAgentReplies(sessionID: firstID, startedAt: .distantPast, completedStreamID: UUID())
        app.recordUnreadAgentReplies(sessionID: secondID, startedAt: .distantPast, completedStreamID: UUID())
        #expect(app.unreadAgentReplies[first.id]?.preview == "Latest reply")
        #expect(app.totalUnreadAgentMessageCount == 3)
        app.markAgentMessagesRead(for: first.id)
        #expect(app.unreadAgentReplies[first.id] == nil)
        #expect(app.unreadAgentReplies[second.id]?.preview == String(localized: "Photo"))
        #expect(app.totalUnreadAgentMessageCount == 1)
    }

    @Test("Clicking the status item dismisses the compact or expanded panel exactly once")
    func statusItemToggle() throws {
        let workspaces = WorkspaceManager()
        let controller = AgentMenuBarController()
        controller.bind(to: workspaces)
        defer { controller.close() }

        let statusWindow = NSWindow(contentRect: NSRect(x: 400, y: 700, width: 34, height: 28),
                                    styleMask: .borderless, backing: .buffered, defer: false)
        let frame = statusWindow.frame
        func mouseDown(at point: NSPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }

        let click = try mouseDown(at: NSPoint(x: frame.midX, y: frame.midY))
        #expect(click.window == nil)
        for expanded in [false, true] {
            controller.togglePopover()
            #expect(controller.isPresented)
            #expect(!controller.isExpanded)
            controller.setExpanded(expanded, animated: false)

            controller.dismissIfOutside(click, statusWindow: statusWindow)
            #expect(controller.isPresented)
            #expect(controller.isExpanded == expanded)
            controller.togglePopover() // The status button's mouse-up action.
            #expect(!controller.isPresented)
            #expect(!controller.isExpanded)
        }

        controller.togglePopover()
        let outside = try mouseDown(at: NSPoint(x: frame.maxX + 1, y: frame.midY))
        controller.dismissIfOutside(outside, statusWindow: statusWindow)
        #expect(!controller.isPresented)
    }

    @Test("The agent panel stays anchored, reverses a collapse, and reopens minimized")
    func panelTransitions() async throws {
        let workspaces = WorkspaceManager()
        let app = workspaces.frontmostAppState
        let agent = AgentProfile(name: "Atlas")
        app.agentProfiles = [agent]
        let id = UUID().uuidString
        app.allSessionSummaries = [
            ChatSession.Summary(id: id, projectId: agent.id, title: "Atlas Chat",
                                createdAt: .now, updatedAt: .now, isPinned: false, agentProvider: .codex)
        ]
        app.updateState(id) { state in
            state.messages = [
                ChatMessage(role: .user, content: "What changed in the menu bar?"),
                ChatMessage(role: .assistant, content: "The conversation opens below the agent. You can keep typing as it expands."),
                ChatMessage(role: .user, content: "How do I collapse it?"),
                ChatMessage(role: .assistant, content: "Click the arrow in the upper left.")
            ]
        }

        let controller = AgentMenuBarController()
        controller.bind(to: workspaces)
        let existing = Set(NSApp.windows)
        controller.open()
        defer { controller.close() }
        let panel = try #require(NSApp.windows.first { !existing.contains($0) && $0 is NSPanel && $0.isVisible })
        let initial = panel.frame
        #expect(initial.height == AgentMenuBarController.minimizedHeight)
        let entrance = panel.contentView?.layer?.animation(forKey: "agentEntrance")
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            #expect(entrance == nil)
        } else {
            let group = try #require(entrance as? CAAnimationGroup)
            #expect(group.duration > 0)
            #expect(group.animations?.compactMap { ($0 as? CABasicAnimation)?.keyPath } == ["opacity", "transform.scale"])
        }
        #expect(!app.isViewingChat(id))
        try await Task.sleep(for: .milliseconds(350))
        try capture(panel, name: "compact")

        let startedAt = Date.now
        let stream = UUID()
        let preview = "The **macOS build** passed. I also checked the menu bar animation and the new unread preview."
        var reply = ChatMessage(role: .assistant, content: "Private tool planning")
        for body in ["I finished the checks.", preview] {
            reply.appendToolCall(ToolCall(id: UUID().uuidString, name: "ide__agent_send_text",
                                          input: ["text": .string(body)], result: "Sent."))
        }
        app.updateState(id) { state in
            state.messages.append(reply)
            state.messages.append(ChatMessage(role: .assistant, content: "Private summary"))
        }
        app.recordUnreadAgentReplies(sessionID: id, startedAt: startedAt, completedStreamID: stream)
        app.recordUnreadAgentReplies(sessionID: id, startedAt: startedAt, completedStreamID: stream)
        try await Task.sleep(for: .milliseconds(300))
        #expect(app.unreadAgentReplies[agent.id]?.preview == preview)
        #expect(app.unreadAgentMessageCount(for: agent.id) == 2)
        #expect(!app.isViewingChat(id))
        #expect(panel.frame == initial)
        try capture(panel, name: "unread")

        // Click the preview itself, between the compact header and the composer.
        let point = NSPoint(x: initial.width / 2, y: initial.height / 2)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            NSApp.postEvent(event, atStart: false)
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while !controller.isExpanded, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(controller.isExpanded)
        let expanded = panel.frame
        #expect(expanded.maxY == initial.maxY)
        #expect(expanded.height == controller.expandedHeight)
        #expect(app.isViewingChat(id))
        #expect(app.unreadAgentReplies[agent.id] == nil)
        try await Task.sleep(for: .milliseconds(90))
        try capture(panel, name: "expanding")
        try await Task.sleep(for: .milliseconds(360))
        try capture(panel, name: "expanded")

        controller.setExpanded(false)
        #expect(!app.isViewingChat(id))
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            #expect(panel.frame == expanded)
        }
        try await Task.sleep(for: .milliseconds(65))
        try capture(panel, name: "collapsing")
        controller.setExpanded(true)
        try await Task.sleep(for: .milliseconds(400))
        #expect(panel.frame == expanded)
        #expect(controller.isExpanded)

        controller.setExpanded(false)
        // The window resizes in SwiftUI's animation completion handler.
        let collapseDeadline = ContinuousClock.now + .seconds(2)
        while panel.frame != initial, ContinuousClock.now < collapseDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(panel.frame == initial)
        #expect(app.unreadAgentMessageCount(for: agent.id) == 0)
        try capture(panel, name: "collapsed")

        controller.setExpanded(true, animated: false)
        controller.setExpanded(false)
        controller.close()
        controller.open()
        try await Task.sleep(for: .milliseconds(350))
        #expect(!controller.isExpanded)
        #expect(panel.frame == initial)
        #expect(!app.isViewingChat(id))
    }

    private func capture(_ panel: NSWindow, name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["RXCODE_MENU_BAR_SCREENSHOT_DIR"] else { return }
        let view = try #require(panel.contentView)
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: URL(filePath: path).appending(component: "\(name).png"))
    }
}
