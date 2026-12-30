import Foundation
import RxCodeChatKit
import RxCodeCore
import RxCodeSync

extension AppState {
    // MARK: Notifications

    /// A tool or provider message boundary starts a new assistant segment.
    func finishAgentReplySegment(for sessionID: String) {
        guard let state = sessionStates[sessionID], state.streamingStartDate != nil,
              state.messages.last?.role == .assistant, state.messages.last?.isStreaming == true,
              state.messages.last?.blocks.contains(where: { $0.isText || $0.toolCall.map { AgentMessagingTool.kind(of: $0) != nil } == true }) == true,
              agentContext(forSession: sessionID)?.role == .conversation else { return }
        sessionStates[sessionID]?.needsNewMessage = true
    }

    /// Keep the badge and its latest delivered bubble together until the conversation is read.
    struct UnreadAgentReplies {
        let count: Int
        let preview: String
    }

    func recordUnreadAgentReplies(
        sessionID: String, startedAt: Date, completedStreamID: UUID? = nil
    ) {
        guard let state = sessionStates[sessionID],
              let streamID = completedStreamID ?? state.activeStreamId,
              assignment(forTurn: streamID) == nil,
              let owner = agentContext(forSession: sessionID), owner.role == .conversation else { return }

        let messages = state.messages
        let isBeingRead = isViewingChat(sessionID)
        var replies: [UUID: [String]] = [:]
        for (messageID, texts) in ChatTranscriptListItem.completedAgentReplies(in: messages, since: startedAt) {
            replies[messageID] = texts
        }
        // Preserve transcript order and never use private assistant text as a preview.
        var added = 0
        var latest: String?
        for message in AgentConversationProjection.visibleMessages(messages)
            where message.role == .assistant && !message.isError && message.timestamp >= startedAt {
            let texts = replies[message.id] ?? []
            guard !texts.isEmpty || !message.attachmentPaths.isEmpty || message.agentPhoto != nil else { continue }
            let count = max(1, texts.count)
            let previous = state.countedUnreadAgentBubbles[message.id, default: 0]
            guard previous < count else { continue }
            sessionStates[sessionID]?.countedUnreadAgentBubbles[message.id] = count
            if !isBeingRead {
                added += count - previous
                let isPhoto = message.agentPhoto != nil || message.attachmentPaths.last?.isImage == true
                latest = texts.last ?? (isPhoto ? String(localized: "Photo") : String(localized: "Attachment"))
            }
        }
        if let latest {
            let count = unreadAgentMessageCount(for: owner.agent.id) + added
            unreadAgentReplies[owner.agent.id] = UnreadAgentReplies(count: count, preview: String(latest.prefix(240)))
        }
    }

    func notifyCompletedAgentBubbles(
        sessionID: String, startedAt: Date, completedStreamID: UUID? = nil
    ) {
        recordUnreadAgentReplies(sessionID: sessionID, startedAt: startedAt, completedStreamID: completedStreamID)
        let channels = notificationRouting[.agentResponseComplete]
        let postLocalBanner = !hookController.isAppActive
        guard channels.contains(.pairedDevices) || (postLocalBanner && channels.contains(.desktop)),
              let state = sessionStates[sessionID],
              let streamID = completedStreamID ?? state.activeStreamId,
              assignment(forTurn: streamID) == nil,
              let owner = agentContext(forSession: sessionID), owner.role == .conversation else { return }

        let messages = state.messages
        var replies: [(text: String, receipt: AssistantReplyReceipt, messageReceipt: AssistantReplyReceipt?)] = []
        let isBeingRead = isViewingChat(sessionID)
        for (messageID, texts) in ChatTranscriptListItem.completedAgentReplies(in: messages, since: startedAt) {
            let handled = state.handledAgentBubbles[messageID, default: 0]
            guard handled < texts.count else { continue }
            sessionStates[sessionID]?.handledAgentBubbles[messageID] = texts.count
            if !isBeingRead {
                let messageReceipt = messages.last { $0.id == messageID }.map {
                    AssistantReplyReceipt(messageID: messageID, text: $0.content)
                }
                replies.append(contentsOf: texts.enumerated().dropFirst(handled).map { index, text in
                    (text, AssistantReplyReceipt(messageID: messageID, text: text, bubbleIndex: index), messageReceipt)
                })
            }
        }
        guard !replies.isEmpty else { return }
        let id = resolveCurrentSessionId(sessionID)
        NotificationService.shared.postAgentReplies(
            from: owner.agent, replies: replies,
            sessionId: id, workspaceID: activeWorkspace.id,
            shouldDeliver: { [weak self] in self?.isViewingChat(id) == false }
        )
    }

    /// Whether an agent's message can reach the user right now: agent messages
    /// are routed to this Mac, or to paired devices and one is paired.
    var canDeliverAgentMessages: Bool {
        !NotificationService.shared.reachableChannels(for: .agentMessage).isEmpty
    }

    /// Records `message` in the agent's conversation and notifies the user on
    /// this Mac and/or paired devices (per the agent-message routing), opening
    /// the agent's conversation when tapped.
    func notifyPhone(fromAgent agent: AgentProfile, title: String?, message: String, sessionId: String?) {
        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let payloadTitle = (trimmedTitle?.isEmpty == false ? trimmedTitle : nil) ?? agent.displayName
        let body = String(message.prefix(600))
        if let index = agentProfiles.firstIndex(where: { $0.id == agent.id }) {
            let notice = AgentProfile.PhoneMessage(body: body, sessionID: sessionId.map(resolveCurrentSessionId))
            agentProfiles[index].phoneMessages.insert(notice, at: 0)
            agentProfiles[index].phoneMessages = Array(agentProfiles[index].phoneMessages.prefix(50))
            persistAgentHub()
        }
        postAgentMessageNotification(
            title: String(payloadTitle.prefix(120)),
            body: body,
            projectId: agent.id,
            sessionId: sessionId.map(resolveCurrentSessionId),
            agent: agent
        )
    }

    /// Delivers an agent-sent message to the platforms chosen for agent messages.
    func postAgentMessageNotification(
        title: String, body: String, projectId: UUID?, sessionId: String?, agent: AgentProfile? = nil
    ) {
        Task {
            await NotificationService.shared.postAgentMessage(
                title: title, body: body, projectId: projectId, sessionId: sessionId,
                workspaceID: activeWorkspace.id, agent: agent
            )
        }
    }
}
