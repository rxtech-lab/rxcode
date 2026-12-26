import Foundation
import Testing
@testable import RxCode
import RxCodeCore

struct AgentMenuBarTests {
    @Test("Preferences persist enablement and fall back to the first local agent")
    @MainActor
    func preferencesPersistenceAndResolution() throws {
        let suite = "AgentMenuBarTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = AgentProfile(name: "SeaBaby")
        let second = AgentProfile(name: "Atlas")

        let prefs = AgentMenuBarPreferences(defaults: defaults)
        #expect(!prefs.isEnabled)
        #expect(prefs.resolvedAgent(in: [first, second])?.id == first.id)

        prefs.isEnabled = true
        prefs.selectedAgentID = second.id

        let reloaded = AgentMenuBarPreferences(defaults: defaults)
        #expect(reloaded.isEnabled)
        #expect(reloaded.selectedAgentID == second.id)
        #expect(reloaded.resolvedAgent(in: [first, second])?.id == second.id)
        // Deleted selection falls back cleanly to the first remaining agent.
        #expect(reloaded.resolvedAgent(in: [first])?.id == first.id)
        #expect(reloaded.resolvedAgent(in: []) == nil)
    }

    @Test("Unread badge formatter caps at 99+ and hides zero")
    func badgeFormatting() {
        #expect(AgentMenuBarBadgeFormatter.text(for: 0) == nil)
        #expect(AgentMenuBarBadgeFormatter.text(for: -3) == nil)
        #expect(AgentMenuBarBadgeFormatter.text(for: 1) == "1")
        #expect(AgentMenuBarBadgeFormatter.text(for: 99) == "99")
        #expect(AgentMenuBarBadgeFormatter.text(for: 100) == "99+")
    }

    @Test("Scroll accumulator expands on deliberate downward scroll and honors cooldown")
    func scrollAccumulatorThresholds() {
        var accumulator = AgentMenuBarScrollAccumulator()
        let start = Date(timeIntervalSince1970: 1_000)

        // Small jitters do not expand.
        #expect(!accumulator.record(deltaY: -6, isPrecise: true, now: start))
        #expect(!accumulator.record(deltaY: -6, isPrecise: true, now: start.addingTimeInterval(0.05)))
        // Crossing -18 triggers expansion.
        #expect(accumulator.record(deltaY: -8, isPrecise: true, now: start.addingTimeInterval(0.10)))

        // Cooldown ignores momentum right after collapse.
        accumulator.reset(cooldown: 0.35, now: start.addingTimeInterval(0.20))
        #expect(!accumulator.record(deltaY: -40, isPrecise: true, now: start.addingTimeInterval(0.30)))
        #expect(accumulator.record(deltaY: -25, isPrecise: true, now: start.addingTimeInterval(0.60)))

        // Pull-down gesture also expands cleanly.
        accumulator.reset()
        #expect(accumulator.record(deltaY: 26, isPrecise: true, now: start.addingTimeInterval(1.0)))
    }

    @Test("ide__agent_menu_bar lets an agent enable, select, and hide the menu bar item")
    @MainActor
    func agentMenuBarToolLifecycle() throws {
        let suite = "AgentMenuBarToolTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let prefs = AgentMenuBarPreferences(defaults: defaults)
        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let seaBaby = AgentProfile(name: "SeaBaby")
        let atlas = AgentProfile(name: "Atlas")
        app.agentProfiles = [seaBaby, atlas]

        let sessionID = "agent-session-\(UUID().uuidString)"
        let summary = ChatSession.Summary(
            id: sessionID,
            projectId: atlas.id,
            title: "Atlas Chat",
            agentProvider: .claudeCode,
            model: "claude-sonnet-4-6"
        )
        app.allSessionSummaries = [summary]

        // Enabling from Atlas's conversation pins Atlas by default.
        let enabledResult = try app.handleAgentMenuBarTool(
            arguments: .object(["enabled": .bool(true)]),
            sessionKey: sessionID,
            preferences: prefs
        )
        #expect(prefs.isEnabled)
        #expect(prefs.selectedAgentID == atlas.id)
        #expect(enabledResult.stringValue == nil)

        // Switching by agent name selects SeaBaby.
        _ = try app.handleAgentMenuBarTool(
            arguments: .object(["agent": .string("SeaBaby")]),
            sessionKey: sessionID,
            preferences: prefs
        )
        #expect(prefs.selectedAgentID == seaBaby.id)

        // Unknown agent name fails cleanly.
        #expect(throws: IDEToolError.self) {
            _ = try app.handleAgentMenuBarTool(
                arguments: .object(["agent": .string("NonExistent")]),
                sessionKey: sessionID,
                preferences: prefs
            )
        }

        // Disabling turns the menu bar item off.
        _ = try app.handleAgentMenuBarTool(
            arguments: .object(["enabled": .bool(false)]),
            sessionKey: sessionID,
            preferences: prefs
        )
        #expect(!prefs.isEnabled)
    }

    @Test("Unread agent replies increment when not viewing and clear when viewed")
    @MainActor
    func unreadAgentReplyCountingAndClearing() {
        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let agent = AgentProfile(name: "SeaBaby")
        app.agentProfiles = [agent]

        let sessionID = "agent-unread-\(UUID().uuidString)"
        let summary = ChatSession.Summary(
            id: sessionID,
            projectId: agent.id,
            title: "SeaBaby Chat",
            agentProvider: .claudeCode,
            model: "claude-sonnet-4-6"
        )
        app.allSessionSummaries = [summary]

        let streamID = UUID()
        let startedAt = Date().addingTimeInterval(-5)
        let userMsg = ChatMessage(role: .user, content: "Hello", timestamp: startedAt.addingTimeInterval(-1))
        let assistantMsg = ChatMessage(
            role: .assistant,
            content: "First bubble\n\nSecond bubble",
            timestamp: startedAt.addingTimeInterval(1)
        )
        app.updateState(sessionID) { state in
            state.activeStreamId = streamID
            state.streamingStartDate = startedAt
            state.messages = [userMsg, assistantMsg]
        }

        app.recordUnreadAgentReplies(sessionID: sessionID, startedAt: startedAt, completedStreamID: streamID)
        #expect(app.unreadAgentMessageCount(for: agent.id) == 2)
        #expect(app.totalUnreadAgentMessageCount == 2)

        // Calling again for the same bubbles does not double count.
        app.recordUnreadAgentReplies(sessionID: sessionID, startedAt: startedAt, completedStreamID: streamID)
        #expect(app.unreadAgentMessageCount(for: agent.id) == 2)

        // Viewing the conversation clears unread count.
        let viewID = UUID()
        app.setViewedChat(sessionID, for: viewID)
        #expect(app.unreadAgentMessageCount(for: agent.id) == 0)
        #expect(app.totalUnreadAgentMessageCount == 0)

        // New bubbles arriving while actively viewed do not bump unread.
        let followUp = ChatMessage(
            role: .assistant,
            content: "Seen right away",
            timestamp: startedAt.addingTimeInterval(3)
        )
        app.updateState(sessionID) { state in
            state.messages.append(followUp)
        }
        app.recordUnreadAgentReplies(sessionID: sessionID, startedAt: startedAt, completedStreamID: streamID)
        #expect(app.unreadAgentMessageCount(for: agent.id) == 0)
    }

    @Test("ide__agent_menu_bar role policy permits mainAgent and direct, denies helper and teammate")
    func toolRolePolicy() {
        #expect(IDEToolRegistry.allTools.contains { $0.name == IDEToolRegistry.agentMenuBarTool.name })
        #expect(AgentToolRoles.denial(of: IDEToolRegistry.agentMenuBarTool.name, role: .mainAgent) == nil)
        #expect(AgentToolRoles.denial(of: IDEToolRegistry.agentMenuBarTool.name, role: .direct) == nil)
        #expect(AgentToolRoles.denial(of: IDEToolRegistry.agentMenuBarTool.name, role: .helper) != nil)
        #expect(AgentToolRoles.denial(of: IDEToolRegistry.agentMenuBarTool.name, role: .teammate) != nil)
    }
}
