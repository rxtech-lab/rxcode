import AgentManagementUI
import RxAgentManagement
import QuickLook
import RxCodeCore
import RxCodeChatKit
import SwiftUI

struct MobileAgentTranscript<AccessoryContent: View>: View {
    let items: [ChatTranscriptListItem]
    var isStreaming = false
    let accessibilityIdentifier: String
    var messageImages: ((ChatMessage, String) -> AnyView)? = nil
    @ViewBuilder var accessoryContent: (ChatTranscriptAccessory) -> AccessoryContent
    @State private var scrollToLatest = true
    @State private var isFollowingLatestTurn = true

    var body: some View {
        MobileTranscriptList(
            items: [.accessory(.init(id: "mobile-top-padding", kind: .topPadding))] + items
                + [.accessory(.init(id: "mobile-bottom-spacer", kind: .custom))],
            isStreaming: isStreaming,
            shouldScrollToBottom: scrollToLatest,
            isAtBottom: $isFollowingLatestTurn,
            accessibilityIdentifier: accessibilityIdentifier,
            messageImages: messageImages
        ) { accessory in
            if accessory.id == "mobile-bottom-spacer" {
                Color.clear.frame(height: MobileTranscriptLayout.agentTail)
            } else if accessory.kind == .streamingIndicator && accessory.id == ChatTranscriptListItem.agentTypingAccessoryID {
                AgentTypingBubble()
            } else {
                accessoryContent(accessory)
            }
        }
        .environment(\.showsTranscriptMessageSlider, false)
        .mobileDismissesKeyboardOnScroll(.interactively)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            try? await Task.sleep(for: .milliseconds(50))
            if !Task.isCancelled { scrollToLatest = false }
        }
    }
}

extension CloudMessage {
    var hasVisibleCloudContent: Bool {
        !isDeleted && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty || showUIPayload != nil)
    }

    var outgoingTranscriptID: UUID? {
        guard senderType == "user" else { return nil }
        return clientMessageId.flatMap(UUID.init(uuidString:)) ?? UUID(uuidString: id)
    }

    var mobileTranscriptMessage: ChatMessage {
        var message = ChatMessage(
            id: CloudMessageTranscriptAdapter.chatMessageID(for: self),
            role: senderType == "user" ? .user : .assistant,
            blocks: text.isEmpty ? [] : [.text(text, id: id + "-text")],
            timestamp: createdDate
        )
        message.attachmentPaths = attachments.map {
            AttachmentInfo(name: $0.filename, path: CloudMessageTranscriptAdapter.attachmentPath(for: $0.id),
                           type: $0.contentType.hasPrefix("image/") ? "image" : "file")
        }
        return message
    }
}

extension FlowcyCloudPendingSend {
    var mobileTranscriptMessage: ChatMessage {
        let displayText = replyQuote.map { AgentMessageMarkup.reply(to: $0, text: text) } ?? text
        var message = ChatMessage(id: id, role: .user,
                                  blocks: displayText.isEmpty ? [] : [.text(displayText, id: clientMessageID + "-text")])
        message.attachmentPaths = files.map {
            AttachmentInfo(name: $0.name, path: $0.url.path, type: $0.thumbnail == nil ? "file" : "image")
        }
        return message
    }
}
