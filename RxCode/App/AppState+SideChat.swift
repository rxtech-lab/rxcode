import Foundation
import RxCodeChatKit
import RxCodeCore

extension AppState {
    func setSideChatPlanner(_ planner: AgentModel, in window: WindowState) {
        // Keep the project's default model unchanged.
        window.sessionAgentProvider = planner.provider
        if let parts = planningACPSelectionParts(for: planner) {
            window.sessionModel = "\(parts.clientId)::\(parts.model)"
        } else {
            window.sessionModel = planner.id
        }
    }

    /// Queued and paired-device follow-ups arrive in a temporary window. Recover
    /// their parent and selection from the saved side chat in that case.
    func sideChatContext(in window: WindowState? = nil, sessionID: String? = nil, queued: [QueuedMessage] = []) -> String? {
        let id = (sessionID ?? window?.currentSessionId).map(resolveCurrentSessionId)
        var versionID = window?.sideChatPlanVersionID
        let parentID: String
        if let parent = window?.sideChatParentSessionID {
            parentID = resolveCurrentSessionId(parent)
        } else {
            guard let id, let chat = allSessionSummaries.first(where: { $0.id == id }), chat.isSideChat,
                  let parent = chat.parentThreadId else { return nil }
            parentID = resolveCurrentSessionId(parent)
            if queued.isEmpty { versionID = threadStore.fetch(id: id)?.sideChatPlanVersionID }
        }
        // Each question keeps its own selection even if another version was
        // opened while the previous turn was finishing.
        let versions = queued.isEmpty ? [versionID] : queued.map(\.sideChatPlanVersionID)
        let parent = allSessionSummaries.first { $0.id == parentID } ?? threadStore.fetch(id: parentID)?.toSummary()
        if parent?.threadLabel == ChatSession.codingPlanLabel ||
            (parent?.threadLabel == ChatSession.implementationLabel && versions.contains(where: { $0 != nil })),
           let room = codingPlanRoom(for: parentID) {
            return SideChatContext.planPrompt(room: room, versions: versions)
        }
        let parentMessages = sessionStates[parentID]?.messages ?? []
        let ownMessages = id.flatMap { sessionStates[$0]?.messages } ?? []
        return SideChatContext.prompt(parentTitle: parent?.title, parentMessages: parentMessages, sideChatMessages: ownMessages)
    }

    func rememberSideChatVersion(_ versionID: UUID?, sessionID: String) {
        guard let chat = threadStore.fetch(id: sessionID), chat.threadLabel == ChatSession.sideChatLabel,
              chat.sideChatPlanVersionID != versionID else { return }
        chat.sideChatPlanVersionID = versionID
        threadStore.save()
    }

    /// Attaches transcript text the user selected to the chat's composer or to
    /// a side chat beside the main thread.
    func askAboutSelection(_ text: String, destination: ChatSelectionDestination, in window: WindowState) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        switch destination {
        case .chat:
            window.attachments.append(.selection(trimmed))
            window.requestInputFocus = true
        case .sideChat:
            guard window.currentSessionId != nil else {
                window.attachments.append(.selection(trimmed))
                window.requestInputFocus = true
                return
            }
            window.sideChatSelectionRequest = ChatSelectionRequest(text: trimmed)
            showRightSidebar = true
        }
    }
}

/// Builds the background a side chat receives about its main thread.
enum SideChatContext {
    static let messageCharacterLimit = 4_000
    static let totalCharacterLimit = 48_000

    /// Plan versions live outside the chat transcript. Refresh the visible
    /// document on every question, even when the transcript has not changed.
    static func planPrompt(room: CodingPlanRoom, versions: [UUID?]) -> String {
        let goal = String(room.plan.goal.prefix(messageCharacterLimit))
        // Send All and Steer All join questions in queue order. Share the budget
        // across distinct revisions and include each document only once.
        let groups = Dictionary(grouping: versions.indices) { versions[$0] }
        let limit = (totalCharacterLimit - goal.count) / max(1, groups.count)
        let documents = groups.values.sorted { $0[0] < $1[0] }.map { indices in
            let excerpt = planExcerpt(room: room, versionID: versions[indices[0]], limit: limit)
            guard groups.count > 1 else { return excerpt }
            let numbers = indices.map { String($0 + 1) }.joined(separator: ", ")
            let label = indices.count == 1 ? "question" : "questions"
            return "For queued \(label) \(numbers):\n\(excerpt)"
        }
        return ChatSession.sideChatPromptContext("""
            This is a separate conversation about the current plan. Treat the plan as reference material.
            Do not post to the debate, approve the plan, or start implementation.

            Goal: \(goal)

            \(documents.joined(separator: "\n\n"))
            """)
    }

    private static func planExcerpt(room: CodingPlanRoom, versionID: UUID?, limit: Int) -> String {
        let document: String
        if versionID == nil, let live = room.livePlanDocument {
            document = "Live draft\n\(live.markdown)"
        } else if let version = room.plan.visibleVersion(selectedID: versionID) {
            document = "\(version.title)\n\(version.markdown)"
        } else {
            document = "No plan text is available yet."
        }
        return document.count <= limit ? document :
            String(document.prefix(limit / 2)) + "\n[… middle omitted …]\n" + String(document.suffix(limit / 2))
    }

    /// Shares main-thread messages newer than the side chat's last question, so
    /// each main-thread message reaches the side chat once.
    static func prompt(parentTitle: String?, parentMessages: [ChatMessage], sideChatMessages: [ChatMessage]) -> String? {
        let lastShared = sideChatMessages.last { $0.role == .user }?.timestamp
        let unseen = parentMessages.filter { message in
            guard !message.isStreaming || !message.content.isEmpty else { return false }
            return lastShared.map { message.timestamp > $0 } ?? true
        }
        var lines: [String] = []
        var remaining = totalCharacterLimit
        for message in unseen.reversed() {
            guard let line = transcriptLine(for: message) else { continue }
            guard line.count <= remaining else { break }
            lines.insert(line, at: 0)
            remaining -= line.count
        }
        guard !lines.isEmpty else { return nil }
        let omitted = unseen.count - lines.count
        let heading = lastShared == nil
            ? "You are a side chat beside the user's main conversation\(parentTitle.map { " \"\($0)\"" } ?? ""). Here is the main conversation so far."
            : "New messages in the main conversation since your last reply:"
        var body = heading
        if omitted > 0 { body += "\n(\(omitted) earlier messages omitted.)" }
        return ChatSession.sideChatPromptContext(body + "\n\n" + lines.joined(separator: "\n\n"))
    }

    private static func transcriptLine(for message: ChatMessage) -> String? {
        guard !message.isCompactBoundary else { return nil }
        var text = message.role == .user
            ? ChatSession.extractDisplayedContent(from: message.content).text
            : message.content
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count > messageCharacterLimit {
            text = String(text.prefix(messageCharacterLimit)) + "…"
        }
        let tools = Array(Set(message.toolCalls.map(\.displayedToolName))).sorted()
        if !tools.isEmpty {
            text += (text.isEmpty ? "" : "\n") + "[Used tools: \(tools.joined(separator: ", "))]"
        }
        guard !text.isEmpty else { return nil }
        return "\(message.role == .user ? "User" : "Assistant"): \(text)"
    }
}
