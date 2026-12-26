import AppKit
import Testing
@testable import RxCode
import RxCodeCore

@MainActor
struct AgentMenuBarPresentationTests {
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

        controller.setExpanded(true)
        let expanded = panel.frame
        #expect(expanded.maxY == initial.maxY)
        #expect(expanded.height == controller.expandedHeight)
        #expect(app.isViewingChat(id))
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
        try await Task.sleep(for: .milliseconds(450))
        #expect(panel.frame == initial)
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
