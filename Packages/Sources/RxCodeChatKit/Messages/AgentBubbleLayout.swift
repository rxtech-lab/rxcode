import AgentMarkdownUI
import SwiftUI
import RxCodeCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Bubbles

nonisolated enum AgentBubbleMetrics {
    #if os(macOS)
    static let maxWidth: CGFloat = 560
    static let oppositeInset: CGFloat = 80
    static let fontSize: CGFloat = 14
    #else
    static let maxWidth: CGFloat = 520
    static let oppositeInset: CGFloat = 48
    static let fontSize: CGFloat = 16
    #endif
    static let cornerRadius: CGFloat = 20
    /// Width the tail occupies beside the bubble body. Bubbles without a tail
    /// reserve it too, so a run of bubbles lines up.
    static let tailWidth: CGFloat = 5
    static let horizontalPadding: CGFloat = 16
    static let verticalPadding: CGFloat = 11
    /// Gap between bubbles from the same sender.
    static let runSpacing: CGFloat = 4
    /// Gap before a bubble when the other sender spoke last.
    static let senderSpacing: CGFloat = 16
}

enum AgentBubblePalette {
    static let outgoing = Color(light: Color.hex(0x0A7CFF), dark: Color.hex(0x0A84FF))
    static let incoming = Color(light: Color.hex(0xE9E9EB), dark: Color.hex(0x2C2C2E))
    static let incomingText = Color(light: .black, dark: .white)
    static let error = Color(light: Color.hex(0xFDE2E1), dark: Color.hex(0x4A1F1D))

    static func markdown(outgoing: Bool) -> MarkdownStyle {
        let text: Color = outgoing ? .white : incomingText
        return MarkdownStyle(
            bodyFontSize: ClaudeTheme.messageSize(AgentBubbleMetrics.fontSize),
            bodyColor: text,
            secondaryColor: text.opacity(0.75),
            accentColor: outgoing ? .white : outgoingLinkColor,
            codeTextColor: text,
            codeBackground: text.opacity(outgoing ? 0.16 : 0.07),
            codeHeaderBackground: text.opacity(0.08),
            borderColor: text.opacity(0.2),
            tableHeaderBackground: text.opacity(0.08),
            lineSpacing: 2,
            blockSpacing: 6,
            cornerRadius: 8
        )
    }

    private static let outgoingLinkColor = Color(light: Color.hex(0x0A7CFF), dark: Color.hex(0x4DA3FF))
}

// MARK: - Layout

public nonisolated struct AgentBubbleReactions: Equatable, Sendable {
    var user: AgentTapback?
    var agent: AgentTapback?

    var isEmpty: Bool { user == nil && agent == nil }

    var accessibilityDescription: String {
        let userLabel = user.map { String(localized: "You: \(String(localized: $0.accessibilityName))") }
        let agentLabel = agent.map { String(localized: "Agent: \(String(localized: $0.accessibilityName))") }
        return [userLabel, agentLabel].compactMap { $0 }.joined(separator: ", ")
    }
}

/// Where a message sits in an agent conversation, used to draw it the way a
/// messaging app does: consecutive messages from one sender stack tightly and
/// only the last bubble of the run gets a tail.
public nonisolated struct AgentBubbleLayout: Equatable, Sendable {
    /// First message from this sender after the other one spoke (or after a
    /// timestamp header). Adds the gap between senders.
    public var startsRun: Bool
    /// Last message from this sender before the other one speaks.
    public var endsRun: Bool
    /// Centered time shown above the message after a long pause.
    public var timestamp: Date?
    /// Received tapbacks, keyed by `AgentMessageMarkup.key` of the bubble text.
    public var reactions: [String: AgentBubbleReactions]
    /// Optional sender name shown above the first bubble of an incoming run (e.g. group chats).
    public var senderName: String?
    /// Group members can have identical display names.
    var senderID: String?

    var showsReceipt = true
    var receivedTapback: AgentTapbackDelivery?

    public init(
        startsRun: Bool = true,
        endsRun: Bool = true,
        timestamp: Date? = nil,
        reactions: [String: AgentBubbleReactions] = [:],
        senderName: String? = nil
    ) {
        self.startsRun = startsRun
        self.endsRun = endsRun
        self.timestamp = timestamp
        self.reactions = reactions
        self.senderName = senderName
    }

    /// A pause this long between two messages shows the time again.
    public static let timestampGap: TimeInterval = 60 * 60
}

nonisolated struct AgentTapbackDelivery: Equatable, Sendable {
    let messageID: UUID
    let timestamp: Date
}

extension ChatTranscriptListItem {
    /// Recomputes run grouping and timestamp headers across every message row
    /// of an agent conversation. Hosts that assemble a transcript from several
    /// pieces (settled and live rows) call this on the combined list.
    public static func applyingAgentLayout(_ items: [ChatTranscriptListItem]) -> [ChatTranscriptListItem] {
        let messageIndices = items.indices.filter {
            if case .message = items[$0].kind { return true }
            return false
        }
        guard !messageIndices.isEmpty else { return items }
        var result = items
        var latestReadIndex: Int?
        var latestDeliveredIndex: Int?
        var previous: ChatMessage?
        var layouts: [AgentBubbleLayout] = []
        for index in messageIndices {
            guard case .message(let message) = items[index].kind else { continue }
            var layout = items[index].agentLayout ?? AgentBubbleLayout()
            let showsTime = message.isBrowserScreenshot || (previous.map {
                message.timestamp.timeIntervalSince($0.timestamp) >= AgentBubbleLayout.timestampGap
            } ?? true)
            let senderChanged = previous?.role != message.role || layouts.last?.senderID != layout.senderID
                || layouts.last?.senderName != layout.senderName
            let startsRun = showsTime || senderChanged
            layout.startsRun = startsRun
            layout.endsRun = true
            layout.timestamp = showsTime ? message.timestamp : nil
            if message.role == .user, let read = message.agentHasRead {
                if read {
                    latestReadIndex = index
                    latestDeliveredIndex = nil
                } else {
                    latestDeliveredIndex = index
                }
            }
            layouts.append(layout)
            previous = message
        }
        for offset in layouts.indices.dropLast() where !layouts[offset + 1].startsRun {
            layouts[offset].endsRun = false
        }
        for (offset, index) in messageIndices.enumerated() {
            if case .message(let message) = items[index].kind, message.agentHasRead != nil {
                layouts[offset].showsReceipt = index == latestReadIndex || index == latestDeliveredIndex
            }
            result[index].agentLayout = layouts[offset]
        }
        return result
    }

    /// Whether an agent conversation shows the typing bubble: the agent is
    /// calling a messaging tool that will show a bubble, and the bubble isn't
    /// there yet. Thinking and other tools show nothing, because the user
    /// only sees what the agent sends.
    @MainActor public static func agentShowsTyping(messages: [ChatMessage], isStreaming: Bool) -> Bool {
        guard isStreaming, let last = messages.last(where: { $0.role == .assistant }) else { return false }
        return AgentConversationProjection.isDeliveringBubble(last)
    }

    /// Accessory id of the typing bubble.
    public static let agentTypingAccessoryID = "agent-typing"

    /// Drops tapback messages from an agent conversation and returns the
    /// reactions on earlier bubbles by message id, bubble key, and sender.
    @MainActor static func foldingTapbacks(_ messages: [ChatMessage]) -> (messages: [ChatMessage], reactions: [UUID: [String: AgentBubbleReactions]], deliveries: [UUID: AgentTapbackDelivery]) {
        var kept: [ChatMessage] = []
        var reactions: [UUID: [String: AgentBubbleReactions]] = [:]
        var deliveries: [UUID: AgentTapbackDelivery] = [:]
        for var message in messages {
            if message.role == .assistant, !message.isError,
               let block = message.blocks.firstIndex(where: { $0.text?.contains(where: { !$0.isWhitespace }) == true }),
               let text = message.blocks[block].text, AgentMessageMarkup.startsAssistantTapback(text) {
                let body = text.drop(while: \.isWhitespace)
                let lineEnd = body.firstIndex(where: \.isNewline) ?? body.endIndex
                let line = body[..<lineEnd].trimmingCharacters(in: .whitespaces)
                let hasClosingQuote = line.hasSuffix("”")
                let isCompleteLine = lineEnd != body.endIndex || !message.isStreaming
                message.blocks[block].text = String(body[lineEnd...].drop(while: \.isNewline))
                if hasClosingQuote || isCompleteLine,
                   let tapback = AgentMessageMarkup.parseTapback(hasClosingQuote ? line : line + "”"),
                   let (id, key) = assistantTapbackTarget(tapback.quote, in: kept, exactQuote: hasClosingQuote, allowPrefix: isCompleteLine) {
                    reactions[id, default: [:]][key, default: .init()].agent = tapback.tapback
                    if reactions[id]?[key]?.isEmpty == true { reactions[id]?[key] = nil }
                    deliveries[id] = tapback.tapback.map { _ in AgentTapbackDelivery(messageID: message.id, timestamp: message.timestamp) }
                }
            }
            guard message.role == .user,
                  let tapback = AgentMessageMarkup.parseTapback(message.content.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                kept.append(message)
                continue
            }
            let key = AgentMessageMarkup.key(tapback.quote)
            if let target = kept.last(where: { candidate in
                if let id = tapback.ownMessageID { return candidate.role == .user && candidate.id == id }
                guard candidate.role == .assistant else { return false }
                return candidate.containsImageQuote(tapback.quote) || agentTextParagraphs(of: candidate).contains { AgentMessageMarkup.key($0) == key }
            }) {
                reactions[target.id, default: [:]][key, default: .init()].user = tapback.tapback
                if reactions[target.id]?[key]?.isEmpty == true { reactions[target.id]?[key] = nil }
            }
        }
        return (kept, reactions, deliveries)
    }

    @MainActor private static func assistantTapbackTarget(
        _ quote: String, in messages: [ChatMessage], exactQuote: Bool, allowPrefix: Bool
    ) -> (UUID, String)? {
        let quoted = AgentMessageMarkup.quote(quote)
        guard !quoted.isEmpty else { return nil }
        var prefixMatch: (UUID, String)?
        var ambiguous = false
        for message in messages.reversed() where message.role == .user && !message.isLegacyAgentNotice {
            if message.containsImageQuote(quoted) { return (message.id, quoted) }
            let displayed = ChatSession.extractDisplayedContent(from: message.content)
            let body = AgentMessageMarkup.quote(AgentMessageMarkup.parseReply(displayed.text).text)
            if exactQuote && body == quoted { return (message.id, AgentMessageMarkup.key(body)) }
            if allowPrefix && body.hasPrefix(quoted) {
                ambiguous = prefixMatch != nil
                prefixMatch = (message.id, AgentMessageMarkup.key(body))
            }
        }
        return ambiguous ? nil : prefixMatch
    }
}

extension ChatMessage {
    nonisolated func imageQuote(at index: Int) -> String {
        "Photo \(index + 1) in message \(id.uuidString)"
    }

    nonisolated func containsImageQuote(_ quote: String) -> Bool {
        guard quote.hasSuffix(id.uuidString) else { return false }
        return localChatImagePaths.indices.contains { imageQuote(at: $0) == quote }
    }
}

/// The text bubbles an agent message shows, in order.
@MainActor func agentTextParagraphs(of message: ChatMessage) -> [String] {
    message.blocks.flatMap { block -> [String] in
        guard block.toolCall == nil, let text = block.text else { return [] }
        return chatTextPieces(AgentMessageMarkup.parseReply(text).text).flatMap { piece -> [String] in
            if case .markdown(let markdown) = piece { return agentMessageParagraphs(markdown) }
            return []
        }
    }
}
