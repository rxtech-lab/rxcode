import Combine
import OSLog
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

extension MobileChatView {
    var visibleAssistantReply: VisibleAssistantReply? {
        guard !usesRuntime else { return nil }
        let peer = state.pairedDesktopPubkey
        let path = state.activePathByDesktop[peer] ?? .relay
        guard scenePhase == .active, isNearBottom, !shouldShowThreadLoading,
              isAgentConversation || !isInitialMessageListHidden,
              state.isPaired, state.connectionState == .connected || path != .relay,
              !MobileDraftSessionID.isDraft(resolvedSessionID) else { return nil }
        let turn = messages.reversed().prefix { $0.role != .user }.reversed()
        guard let message = AssistantReplyReceipt.latestTextMessage(in: turn) else { return nil }
        var receipts = [AssistantReplyReceipt(messageID: message.id, text: message.content)]
        if isAgentConversation || attachmentAgent != nil {
            receipts += ChatTranscriptListItem.agentReplyReceipts(in: [message])
        }
        return VisibleAssistantReply(peer: peer, receipts: receipts)
    }

    struct VisibleAssistantReply: Equatable {
        let peer: String
        let receipts: [AssistantReplyReceipt]
    }

    // MARK: - Active Thread Layout

    @ViewBuilder
    var modelControls: some View {
        if let runtimeChat {
            MobileRuntimeModelButton(chat: runtimeChat).padding(.horizontal, 16).padding(.bottom, 6)
        } else if !usesRuntime, let summary = state.sessionSummary(sessionID: sessionID) {
            let streamID = summary.isStreaming ? summary.computerUseStreamID : nil
            if !isAgentConversation || streamID != nil {
                HStack(spacing: 8) {
                    if !isAgentConversation { MobileChatModelButton(summary: summary) }
                    if let streamID {
                        Button {
                            MobileHaptics.buttonTap()
                            watchedTurn = WatchedTurn(id: streamID)
                        } label: {
                            ViewThatFits(in: .horizontal) {
                                Label("Watch Codex", systemImage: "macwindow").fixedSize()
                                Label("Watch", systemImage: "macwindow").fixedSize()
                                Image(systemName: "macwindow")
                            }
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .frame(minHeight: 34)
                            .glassEffect(.regular.interactive(), in: .capsule)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .layoutPriority(1)
                        .accessibilityLabel("Watch Codex")
                        .accessibilityIdentifier("watch-codex")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 6)
            }
        }
    }
}
