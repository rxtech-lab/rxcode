import QuickLook
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI
#if DEBUG
import QuartzCore
#endif

enum MobileTranscriptLayout {
    static let agentTail: CGFloat = 36
}

/// Both conversation hosts supply their own history and attachments to the same list.
struct MobileTranscriptList<Accessory: View>: View {
    let items: [ChatTranscriptListItem]
    var isStreaming = false
    var shouldScrollToBottom = false
    var scrollToBottomAnimated = true
    @Binding var isAtBottom: Bool
    var hasMorePrevious: () -> Bool = { false }
    var loadMorePrevious: (() async throws -> Void)?
    let accessibilityIdentifier: String
    var messageImages: ((ChatMessage, String) -> AnyView)?
    var agentPhoto: ((ChatMessage, AgentPhotoReference) -> AnyView)?
    var loadLinkedImage: ((UUID, String) async throws -> Data)?
    @State private var imageLink: ChatImageLink?
    @ViewBuilder var accessory: (ChatTranscriptAccessory) -> Accessory

    var body: some View {
        ChatTranscriptList(
            items: items, isStreaming: isStreaming, shouldScrollToBottom: shouldScrollToBottom,
            scrollToBottomAnimated: scrollToBottomAnimated, isAtBottom: $isAtBottom,
            hasMorePrevious: hasMorePrevious, loadMorePrevious: loadMorePrevious,
            rowPadding: EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16),
            accessibilityIdentifier: accessibilityIdentifier, messageImages: messageImages, agentPhoto: agentPhoto,
            openImageLink: { link in
                if case .local = link, loadLinkedImage == nil { return false }
                MobileHaptics.buttonTap()
                imageLink = link
                return true
            }
        ) { item in
            if item.kind == .topPadding {
                Color.clear.frame(height: 8)
            } else {
                accessory(item)
            }
        }
        .sheet(item: $imageLink) { link in
            MobileLinkedImageSheet(link: link, loadLocal: loadLinkedImage)
                .mobileSheetPresentation([.large])
        }
    }
}

/// Explicit inputs for the native list. Keep captured app state out of its
/// rendering closure so unrelated @Published changes cannot refresh every cell.
struct MobileChatTranscriptSnapshot: Equatable {
    var peer: String = ""
    var agentConversation = false
    var runtimeAgentWorking = false
    let sessionID: String
    var messages: [ChatMessage]
    var isLoadingHistory = false
    var isLoadingPrevious: Bool
    var showsEndLoading: Bool
    /// Messages that have not reached the Mac, in the order they were sent.
    var pendingMessages: [PendingMessage] = []
    /// Tool calls waiting for the user's approval, shown as cards after the messages.
    var permissions: [PendingConfirmationPayload] = []
    var isStreaming: Bool
    var isThinking: Bool
    var shouldScrollToBottom: Bool
    var scrollToBottomAnimated: Bool
    var hasMorePrevious: Bool
    var tailSpacer: CGFloat

    struct PendingMessage: Equatable {
        let id: UUID
        let isAttachment: Bool
    }

    @MainActor var showsTyping: Bool {
        agentConversation && pendingMessages.isEmpty && permissions.isEmpty
            && ((runtimeAgentWorking && messages.last?.role == .user) ||
                (messages.last(where: { $0.role == .user })?.agentHasRead == true
                 && ChatTranscriptListItem.agentShowsTyping(messages: messages, isStreaming: isStreaming)))
    }

    @MainActor var items: [ChatTranscriptListItem] {
        #if DEBUG
        let start = CACurrentMediaTime()
        #endif
        var rows: [ChatTranscriptListItem] = [.accessory(.init(id: "mobile-top-padding", kind: .topPadding))]
        let content = ChatTranscriptListItem.items(for: messages, agentConversation: agentConversation)
        if isLoadingPrevious && (!agentConversation || !content.isEmpty) {
            rows.append(.accessory(.init(id: "mobile-loading-previous", kind: .loadingPrevious)))
        }
        rows += content
        rows += pendingMessages.map { pending in
            .accessory(.init(id: pending.isAttachment ? MobileChatTranscript.pendingAttachmentAccessoryID : "mobile-outgoing-text",
                             kind: pending.isAttachment ? .custom : .outgoingText, pendingUserMessageID: pending.id))
        }
        rows += permissions.map {
            .accessory(.init(id: MobileChatTranscript.permissionAccessoryPrefix + $0.id, kind: .custom))
        }
        if runtimeAgentWorking && showsTyping {
            rows.append(.accessory(.init(id: ChatTranscriptListItem.agentTypingAccessoryID, kind: .streamingIndicator)))
        }
        // Keep the footer identity stable as typing and loading indicators appear.
        rows.append(.accessory(.init(id: "mobile-bottom-spacer", kind: .custom)))
        #if DEBUG
        MobileChatPerformanceDiagnostics.record("transcript_build", since: start, messages: messages.count, rows: rows.count)
        #endif
        return rows
    }
}

struct MobileChatTranscript: View, Equatable {
    let state: MobileAppState
    let snapshot: MobileChatTranscriptSnapshot
    @Binding var isAtBottom: Bool
    let loadMorePrevious: () async throws -> Void
    /// Read by the pending row itself so upload progress doesn't rebuild the list.
    var pendingAttachment: MobileAgentAttachmentDraft?
    var agentActions: AgentConversationActions?
    /// Sends a decision on a permission card; returns whether it was sent.
    var respondToPermission: (PendingConfirmationPayload, MobilePermissionDecision) async -> Bool = { _, _ in false }
    @State private var photoWarmer = MobileChatPhotoWarmer()
    @State private var previewedFile: URL?

    static let pendingAttachmentAccessoryID = "mobile-pending-attachment"
    static let permissionAccessoryPrefix = "mobile-permission-"

    static func == (lhs: Self, rhs: Self) -> Bool {
        // The binding and paging action retain their destinations for this
        // session. Session identity is included so navigation replaces them.
        lhs.snapshot == rhs.snapshot
    }

    var body: some View {
        #if DEBUG
        let _ = MobileChatPerformanceDiagnostics.recordTranscriptBodyUpdate()
        #endif
        let items = snapshot.items
        MobileTranscriptList(
            items: items,
            isStreaming: snapshot.isStreaming,
            shouldScrollToBottom: snapshot.shouldScrollToBottom,
            scrollToBottomAnimated: snapshot.scrollToBottomAnimated,
            isAtBottom: $isAtBottom,
            hasMorePrevious: { snapshot.hasMorePrevious },
            loadMorePrevious: loadMorePrevious,
            accessibilityIdentifier: "chat-message-list",
            messageImages: { message, path in
                AnyView(photo(path, in: message)
                    .onAppear { photoWarmer.warm(around: message.id) }
                    .id("\(snapshot.peer)/\(snapshot.sessionID)/\(message.id)/\(path)"))
            },
            agentPhoto: snapshot.agentConversation ? { message, reference in
                AnyView(MobileChatImage(state: state, peer: snapshot.peer, session: snapshot.sessionID,
                                        messageID: message.id, path: reference.filename, attachmentIndex: nil,
                                        usesBubbleStyle: true, remotePhoto: reference)
                    .id(message.id))
            } : nil,
            loadLinkedImage: state.runtimeSession == nil && state.pairedDesktopPubkey == snapshot.peer ? { messageID, path in
                guard state.pairedDesktopPubkey == snapshot.peer else { throw URLError(.networkConnectionLost) }
                let request = AgentRequestPayload.ChatImage(sessionID: snapshot.sessionID, messageID: messageID,
                                                           path: path, isLinkPreview: true)
                let data = try await MobileChatImage.fetch(request, state: state)
                guard state.pairedDesktopPubkey == snapshot.peer else { throw URLError(.networkConnectionLost) }
                return data
            } : nil
        ) { accessory in
            accessoryContent(accessory)
        }
        .overlay {
            // A history page can consist entirely of private tool activity.
            // Keep the composer and any already visible bubbles available.
            if snapshot.agentConversation, snapshot.isLoadingHistory || snapshot.isLoadingPrevious,
               snapshot.permissions.isEmpty, !items.contains(where: { !$0.isMessageListAccessory }) {
                ProgressView("Loading chat…")
                    .accessibilityIdentifier("agent-history-loading")
                    .allowsHitTesting(false)
            }
        }
        .environment(\.agentConversationActions, agentActions)
        // Photos without a recorded size take their card shape from the copy
        // saved on this phone, such as one the user uploaded.
        .environment(\.agentImagePixelSize, { message, attachment in
            MobileChatImage.pixelSize(at: photo(attachment.path, in: message).file)
        })
        .environment(\.openAgentAttachment, { attachment in
            MobileHaptics.buttonTap()
            previewedFile = try await Self.downloadSentFile(attachment)
        })
        .quickLookPreview($previewedFile)
        .onChange(of: items.flatMap(\.imageSourceMessages).map { "\($0.id):\($0.attachmentPaths.count)" }, initial: true) {
            var seen = Set<UUID>()
            let messages = items.flatMap(\.imageSourceMessages).filter { seen.insert($0.id).inserted }
            photoWarmer.update(messages.flatMap { message in message.attachedChatImagePaths.map { photo($0, in: message) } })
        }
    }

    /// Saves a file the agent sent from its stored copy, once per transfer.
    static func downloadSentFile(_ attachment: AttachmentInfo) async throws -> URL {
        guard let transfer = attachment.transfer else { throw MobileSentFileError.onlyOnMac }
        let name = (transfer.filename as NSString).lastPathComponent
        let folder = URL.cachesDirectory.appending(path: "AgentFiles/\(transfer.ticket)", directoryHint: .isDirectory)
        let file = folder.appending(path: name.isEmpty ? attachment.name : name)
        if FileManager.default.fileExists(atPath: file.path) { return file }
        guard transfer.expiresAt.map({ $0 > .now }) ?? true else { throw MobileSentFileError.expired }
        let bytes = try await MobileChatImage.downloadSentCopy(transfer)
        try await Task.detached(priority: .userInitiated) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try bytes.write(to: file, options: .atomic)
        }.value
        return file
    }

    private func photo(_ path: String, in message: ChatMessage) -> MobileChatImage {
        MobileChatImage(state: state, peer: snapshot.peer,
                        session: snapshot.sessionID, messageID: message.id, path: path,
                        attachmentIndex: message.attachmentPaths.firstIndex { $0.path == path },
                        usesBubbleStyle: message.role == .user && snapshot.agentConversation,
                        transfer: message.attachmentPaths.first { $0.path == path }?.transfer)
    }

    @ViewBuilder
    private func accessoryContent(_ accessory: ChatTranscriptAccessory) -> some View {
        switch accessory.kind {
        case .topPadding: EmptyView()
        case .loadingPrevious:
            HStack {
                Spacer()
                ProgressView()
                Spacer()
            }
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .transition(.opacity)
        case .streamingIndicator where accessory.id == ChatTranscriptListItem.agentTypingAccessoryID:
            AgentTypingBubble()
        case .loadingNext, .streamingIndicator:
            MobileStreamingIndicator(isThinking: snapshot.isThinking)
                .transition(.opacity)
        case .endActions:
            EmptyView()
        case .outgoingText:
            if let id = accessory.pendingUserMessageID {
                MobileAgentOutboxRow(outbox: state.agentOutbox, messageID: id)
            }
        case .custom:
            if accessory.id == "mobile-bottom-spacer" {
                VStack(spacing: 0) {
                    if snapshot.showsEndLoading {
                        MobileStreamingIndicator(isThinking: snapshot.isThinking)
                            .padding(.bottom, 12)
                    } else if !snapshot.runtimeAgentWorking && snapshot.showsTyping {
                        AgentTypingBubble()
                            .padding(.bottom, 12)
                    }
                    Color.clear.frame(height: snapshot.tailSpacer)
                }
            } else if accessory.id == Self.pendingAttachmentAccessoryID, let pendingAttachment {
                MobileAgentPendingSendRow(state: state, draft: pendingAttachment)
            } else if let confirmation = snapshot.permissions.first(where: { Self.permissionAccessoryPrefix + $0.id == accessory.id }),
                      let permission = confirmation.permission {
                MobilePermissionCard(confirmation: confirmation, permission: permission) { decision in
                    await respondToPermission(confirmation, decision)
                }
                // UIKit can assign the same hosting cell to another request.
                .id(confirmation.id)
                .transition(.opacity)
            }
        }
    }
}

enum MobileSentFileError: LocalizedError {
    case onlyOnMac, expired

    var errorDescription: String? {
        switch self {
        case .onlyOnMac: String(localized: "This file is only on your Mac.")
        case .expired: String(localized: "This file is no longer available on your phone. Files the agent sends stay available for 7 days; open it on your Mac.")
        }
    }
}
