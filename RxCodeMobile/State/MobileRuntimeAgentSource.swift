import Foundation
import RuntimeProtocol
import RxCodeChatKit
import RxCodeCore
import RxCodeSync

/// The runtime bridge owns provider continuity and already supplies only the
/// agent's public messages. No project, photo or relay operations are exposed.
struct MobileRuntimeAgentSource: MobileChatSource {
    let contact: RemoteAgentContact
    let input: RemoteAgentInput
    var peer: String { contact.id }
    var messages: [ChatMessage] { input.messages }
    var canDeleteSentMessages: Bool { contact.canChat }
    var runtimePromptDeletions: RuntimePromptDeletions? { input.promptDeletions }
    var isStreaming: Bool { input.isStreaming }
    var isLoading: Bool { false }
    var isLoadingMore: Bool { false }
    var hasMore: Bool { false }
    var queue: [QueuedUserMessage] { [] }
    var permissions: [PendingConfirmationPayload] {
        guard let approval = input.approval, input.decide != nil else { return [] }
        return [approval.mobileCard(sessionID: contact.id, projectID: nil, title: input.approvalSource ?? contact.name)]
    }

    // This transport pushes the complete public history into the view.
    func subscribe(agent: Bool) async {}
    func loadMore() async {}
    func send(_ text: String, projects: [UUID], cloudProjects: [String], resume: Bool) async -> Bool {
        guard input.canSend, projects.isEmpty, cloudProjects.isEmpty, !resume else { return false }
        input.send(text)
        return true
    }

    func stop() async { input.stop() }
    func removeQueued(_ id: UUID) async {}
    func editQueued(_ id: UUID, text: String?, interrupt: Bool) async throws { throw URLError(.unsupportedURL) }

    func decide(_ id: String, decision: MobilePermissionDecision) async throws {
        guard input.approval?.id.uuidString == id, !input.offline, !input.busy,
              let decide = input.decide, decision != .allowAlways else { throw URLError(.notConnectedToInternet) }
        decide(decision == .allowOnce)
    }
}

extension RemoteAgentInput {
    var composerNotice: MobileAgentNotice? {
        if let connectionNotice { return .connection(connectionNotice, reconnect) }
        if offline { return RemoteAgents.showsReconnectStatus ? .reconnecting : nil }
        if let missingProvider { return .missingProvider(missingProvider) }
        if let retry { return .retry(retry) }
        if approval != nil && decide == nil { return .awaitingApproval }
        return nil
    }
}
