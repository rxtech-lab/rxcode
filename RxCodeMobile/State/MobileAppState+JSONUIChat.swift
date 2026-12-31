import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import Foundation

extension MobileAppState {
    /// Capture the pairing at presentation time. Never use a cached contact to authorize a send.
    func pairedChatHost(
        session: String? = nil,
        agent: UUID? = nil,
        deliver: @escaping @MainActor (MobileAppState, AgentRequestPayload) async throws -> AgentResultPayload = {
            try await $0.performAgentRequest($1)
        }
    ) -> JSONUIChatHost {
        let origin = activePairedDesktop?.id
        return { [weak self] message in
            guard let self, origin == activePairedDesktop?.id else { throw JSONUIChatError.stale }
            let project: UUID
            let thread: String?
            let device: String?
            switch message.target {
            case .current:
                guard let session, let id = agent ?? sessionSummary(sessionID: session)?.projectId else {
                    throw JSONUIChatError.stale
                }
                project = id
                thread = session
                device = origin
            case .project(let id, let target, let requested):
                project = id
                thread = target
                device = requested ?? origin
            }
            guard let device, let desktop = pairedDesktops.first(where: { $0.id == device }) else {
                throw JSONUIChatError.unavailable
            }
            let name = device == origin ? projects.first(where: { $0.id == project })?.name : nil
            let detail = message.target == .current ? "Current conversation" :
                (name ?? project.uuidString) + " · " + (thread ?? "New chat")
            return JSONUIChatDelivery(desktop.displayName + " · " + detail) { [weak self] requestID in
                guard let self, origin == activePairedDesktop?.id,
                      pairedDesktops.contains(where: { $0.id == device }) else { throw JSONUIChatError.stale }
                if origin != device { try await activateDesktop(desktop) }
                guard activePairedDesktop?.id == device, isPaired, isDesktopTaskSyncReady else {
                    throw JSONUIChatError.unavailable
                }
                if message.target == .current, let agent {
                    guard receivedLiveAgentHub, let current = agentHub.agents.first(where: { $0.id == agent })?.primarySessionId,
                          resolveSessionID(current) == thread.map(resolveSessionID) else { throw JSONUIChatError.stale }
                } else {
                    guard (message.target == .current && project == Project.globalChatID) ||
                            projects.contains(where: { $0.id == project }) else { throw JSONUIChatError.unavailable }
                    if let thread {
                        guard let summary = sessionSummary(sessionID: thread), summary.projectId == project,
                              !summary.isArchived else { throw JSONUIChatError.stale }
                    }
                }
                var request = AgentRequestPayload(clientRequestID: requestID, operation: .sendChatAction,
                                                  text: message.text, messageSessionID: thread.map(resolveSessionID))
                request.chatProjectID = project
                // A retry reuses its ID. Don't let the result publisher replay the previous failure.
                if latestAgentResult?.clientRequestID == requestID { latestAgentResult = nil }
                let result = try await deliver(self, request)
                guard isPaired, activePairedDesktop?.id == device, result.clientRequestID == requestID, result.ok,
                      let accepted = result.sessionID, !accepted.isEmpty,
                      thread.map({ self.resolveSessionID($0) == self.resolveSessionID(accepted) }) ?? true
                else { throw JSONUIChatError.stale }
                if message.target != .current {
                    pendingDeepLink = MobileDeepLink(sessionID: accepted, projectID: project, opensRemoteWorkspace: true)
                }
            }
        }
    }
}
