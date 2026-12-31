import RxCodeChatKit
import RxCodeCore
import SwiftUI

struct AgentMenuBarPreview: View, Equatable {
    let messages: ArraySlice<ChatMessage>

    var body: some View {
        let previewText = latestPreviewText
        return ZStack(alignment: .leading) {
            if let previewText {
                Text(previewText)
                    .font(.system(size: 13))
                    .foregroundStyle(.primary.opacity(0.85))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(maxWidth: 260, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                    )
                    .padding(.horizontal, 14)
                    .padding(.top, 14)
                    .blur(radius: 4.5)
                    .opacity(0.8)
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .mask(
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: .black.opacity(0.6), location: 0.35),
                    .init(color: .black, location: 0.85),
                    .init(color: .clear, location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }

    private var latestPreviewText: String? {
        let visible = AgentConversationProjection.visibleMessages(Array(messages))
        for message in visible.reversed() {
            let trimmed = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return String(trimmed.prefix(240)) }
        }
        return nil
    }
}

struct AgentMenuBarTranscript: View, Equatable {
    let agentName: String
    let messages: [ChatMessage]
    let isStreaming: Bool
    let isSending: Bool

    @State private var followingLatest = true

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.agentName == rhs.agentName && lhs.isStreaming == rhs.isStreaming
            && lhs.isSending == rhs.isSending && lhs.messages == rhs.messages
    }

    var body: some View {
        let transcriptItems = buildTranscriptItems()
        return Group {
            if transcriptItems.count <= 1 && !isStreaming {
                ContentUnavailableView {
                    Label("Say hi to \(agentName)", systemImage: "bubble.left.and.bubble.right")
                } description: {
                    Text("Messages stay synced with your agent conversation in Flowcy.")
                }
                .padding(.top, 70)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ChatTranscriptList(
                    items: transcriptItems,
                    isStreaming: isStreaming,
                    shouldScrollToBottom: isSending,
                    isAtBottom: $followingLatest,
                    rowPadding: EdgeInsets(top: 6, leading: 12, bottom: 16, trailing: 12),
                    accessibilityIdentifier: "agent-menubar-transcript"
                ) { accessory in
                    switch accessory.kind {
                    case .topPadding:
                        Color.clear.frame(height: 78)
                    case .streamingIndicator where accessory.id == ChatTranscriptListItem.agentTypingAccessoryID:
                        AgentTypingBubble()
                    default:
                        EmptyView()
                    }
                }
                .environment(\.isAgentConversation, true)
                .environment(\.showsTranscriptMessageSlider, false)
                .modifier(DesktopAgentPhotoRendering())
                .mask(
                    VStack(spacing: 0) {
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.0),
                                .init(color: .black.opacity(0.35), location: 0.45),
                                .init(color: .black, location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 82)
                        Rectangle().fill(.black)
                    }
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func buildTranscriptItems() -> [ChatTranscriptListItem] {
        var items: [ChatTranscriptListItem] = [
            .accessory(ChatTranscriptAccessory(id: "menubar-top-padding", kind: .topPadding)),
        ]
        items += ChatTranscriptListItem.items(for: messages, agentConversation: true)
        if ChatTranscriptListItem.agentShowsTyping(messages: messages, isStreaming: isStreaming) {
            items.append(.accessory(ChatTranscriptAccessory(
                id: ChatTranscriptListItem.agentTypingAccessoryID,
                kind: .streamingIndicator
            )))
        }
        return items
    }
}
