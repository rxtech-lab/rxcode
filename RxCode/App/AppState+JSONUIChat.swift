import Foundation
import RxCodeChatKit
import RxCodeCore
import RxCodeSync

extension AppState {
    struct ChatActionRequest {
        let project: UUID
        let thread: String?
        let text: String
        let task: Task<String, Error>
    }

    func chatActionHost(window: WindowState, session: String?) -> JSONUIChatHost {
        { [weak self, weak window] message in
            guard let self, let window else { throw JSONUIChatError.stale }
            let project: UUID
            let thread: String?
            let destination: String
            switch message.target {
            case .current:
                guard let session, let id = window.selectedProject?.id,
                      window.currentSessionId.map(resolveCurrentSessionId) == resolveCurrentSessionId(session)
                else { throw JSONUIChatError.stale }
                project = id
                thread = session
                destination = "Current conversation · " + (window.selectedProject?.name ?? "")
            case .project(let id, let target, let device):
                guard device == nil, let found = projects.first(where: { $0.id == id }) else {
                    throw JSONUIChatError.unavailable
                }
                project = id
                thread = target
                destination = found.name + " · " + (target ?? "New chat")
            }
            return JSONUIChatDelivery(destination) { [weak self, weak window] requestID in
                guard let self, let window else { throw JSONUIChatError.stale }
                if message.target == .current {
                    guard window.selectedProject?.id == project,
                          window.currentSessionId.map(resolveCurrentSessionId) == thread.map(resolveCurrentSessionId)
                    else { throw JSONUIChatError.stale }
                }
                _ = try await deliverChatAction(project: project, thread: thread, text: message.text, id: requestID)
            }
        }
    }

    /// A phone may retry after the Mac accepted its request but the receipt was lost.
    func deliverChatAction(project: UUID, thread: String?, text: String, id: UUID) async throws -> String {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf16.count <= 32_000 else { throw AgentHubError.emptyMessage }
        if let existing = chatActionDeliveries[id] {
            guard existing.project == project, existing.text == text,
                  existing.thread.map(resolveCurrentSessionId) == thread.map(resolveCurrentSessionId)
            else { throw JSONUIChatError.stale }
            return resolveCurrentSessionId(try await existing.task.value)
        }
        let task = Task { @MainActor in
            let session = thread.map(resolveCurrentSessionId)
            if let agent = agentProfile(id: project) {
                guard let session, agentConversationSummary(agent)?.id == session else { throw JSONUIChatError.stale }
                return try await receiveAgentMessage(project, text: text, messageID: id, expectedSessionID: session)
            }
            let workspaceChat = project == Project.globalChatID && session != nil
            guard let target = workspaceChat ? globalChatProject : projects.first(where: { $0.id == project }) else {
                throw JSONUIChatError.unavailable
            }
            let context = WindowState()
            context.selectedProject = target
            guard await checkProjectFolder(in: context),
                  workspaceChat || projects.contains(where: { $0.id == project && $0.path == target.path }) else {
                throw JSONUIChatError.unavailable
            }
            if let session {
                guard let summary = allSessionSummaries.first(where: { $0.id == session }),
                      summary.projectId == project, !summary.isArchived, !summary.isSideChat,
                      !isWorktreeChatReadOnly(session) else { throw JSONUIChatError.stale }
                await hydrateSessionIfNeeded(summary: summary, project: target)
                guard workspaceChat || projects.contains(where: { $0.id == project && $0.path == target.path }),
                      allSessionSummaries.contains(where: {
                          $0.id == session && $0.projectId == project && !$0.isArchived && !$0.isSideChat
                      }), !isWorktreeChatReadOnly(session)
                else { throw JSONUIChatError.stale }
                let state = stateForSession(session)
                if state.messages.contains(where: { $0.id == id }) { return session }
                guard !state.isStreaming, !state.queueDispatchInProgress else { throw JSONUIChatError.busy }
            }
            let result = try await sendCrossProject(projectId: session == nil ? project : nil, threadId: session,
                                                    prompt: text, messageID: id, waitForResponse: false, timeoutSeconds: 2)
            if let error = result.error { throw AgentHubError.sendFailed(error) }
            guard !result.threadId.isEmpty else { throw JSONUIChatError.unavailable }
            return result.threadId
        }
        chatActionDeliveries[id] = ChatActionRequest(project: project, thread: thread, text: text, task: task)
        do {
            let session = try await task.value
            completedChatActions.append(id)
            if completedChatActions.count > 256 { chatActionDeliveries[completedChatActions.removeFirst()] = nil }
            return session
        } catch {
            chatActionDeliveries[id] = nil
            throw error
        }
    }
}
