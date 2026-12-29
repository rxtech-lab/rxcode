import Foundation
import RxAuthSwift
import RxCodeCore
import UniformTypeIdentifiers

nonisolated protocol FlowcyCloudTransport: Sendable {
    func contacts() async throws -> CloudContactsPayload
    func models(forceRefresh: Bool) async throws -> [CloudAgentModelOption]
    func createAgent(name: String, bio: String?, instructions: String, modelId: String?,
                     avatarPrompt: String?, generateAvatar: Bool?) async throws -> CloudAgentContact
    func createGroup(title: String, agentIds: [String], maxExchangeTurns: Int?) async throws -> CloudConversation
    func direct(agentId: String) async throws -> CloudConversation
    func generateAvatar(agentId: String, prompt: String?) async throws -> CloudAgentContact
    func avatar(for agent: CloudAgentContact) async throws -> Data
    func uploadAttachment(conversationId: String?, filename: String, contentType: String,
                          data: Data) async throws -> CloudMessageAttachment
    func downloadAttachment(id: String) async throws -> Data
    func postMessage(conversationId: String, text: String, attachmentIds: [String],
                     mentionedAgentIds: [String], clientMessageId: String) async throws -> CloudMessage
    func postMessage(conversationId: String, text: String, attachmentIds: [String],
                     mentionedAgentIds: [String], clientMessageId: String,
                     replyToMessageId: String?, metadata: [String: JSONValue]?) async throws -> CloudMessage
    func sendTapback(conversationId: String, reaction: String, message: String,
                     targetMessageId: String?, ownMessageId: String?, formattedText: String?,
                     clientMessageId: String) async throws -> CloudMessage
    func deleteMessage(conversationId: String, messageId: String) async throws
    @discardableResult
    func clearMessages(conversationId: String) async throws -> Int
    func markRead(conversationId: String, lastReadSeq: Int) async throws
    func stop(conversationId: String) async throws
    func events(conversationId: String, afterSeq: Int) -> AsyncStream<CloudConversationEvent>
}

extension FlowcyCloudTransport {
    func postMessage(conversationId: String, text: String, attachmentIds: [String],
                     mentionedAgentIds: [String], clientMessageId: String,
                     replyToMessageId: String?, metadata: [String: JSONValue]?) async throws -> CloudMessage {
        try await postMessage(
            conversationId: conversationId, text: text, attachmentIds: attachmentIds,
            mentionedAgentIds: mentionedAgentIds, clientMessageId: clientMessageId
        )
    }

    func sendTapback(conversationId: String, reaction: String, message: String,
                     targetMessageId: String?, ownMessageId: String?, formattedText: String?,
                     clientMessageId: String) async throws -> CloudMessage {
        try await postMessage(
            conversationId: conversationId, text: formattedText ?? "[Tapback] \(reaction) “\(message)”",
            attachmentIds: [], mentionedAgentIds: [], clientMessageId: clientMessageId
        )
    }

    func deleteMessage(conversationId: String, messageId: String) async throws {}
    @discardableResult
    func clearMessages(conversationId: String) async throws -> Int { 0 }
}

extension CloudAgentClient: FlowcyCloudTransport {
    func createAgent(name: String, bio: String?, instructions: String, modelId: String?,
                     avatarPrompt: String?, generateAvatar: Bool?) async throws -> CloudAgentContact {
        try await createAgent(
            name: name, bio: bio, instructions: instructions, modelId: modelId,
            avatarPrompt: avatarPrompt, generateAvatar: generateAvatar, flowcyToolsEnabled: nil
        )
    }

    func postMessage(conversationId: String, text: String, attachmentIds: [String],
                     mentionedAgentIds: [String], clientMessageId: String) async throws -> CloudMessage {
        try await postMessage(
            conversationId: conversationId, text: text, attachmentIds: attachmentIds,
            mentionedAgentIds: mentionedAgentIds, clientMessageId: clientMessageId,
            replyToMessageId: nil, metadata: nil
        )
    }
}

enum FlowcyCloudConnection: Equatable {
    case idle, connecting, connected, reconnecting, revoked
}

struct FlowcyCloudSendTask {
    let id: UUID
    let task: Task<Void, Never>
}

struct FlowcyCloudPendingSend: Identifiable {
    enum Phase: Equatable {
        case uploading
        case sending
        case failed(String)
    }

    let id = UUID()
    let text: String
    let files: [MobileAgentAttachmentDraft.File]
    let mentionedAgentIDs: [String]
    var projects: [ProjectMentionSelection] = []
    let replyToMessageID: String?
    let replyQuote: String?
    var uploadedAttachmentIDs: [String] = []
    var phase: Phase

    var clientMessageID: String { id.uuidString }
}
