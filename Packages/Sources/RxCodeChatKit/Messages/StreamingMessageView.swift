import SwiftUI
import Combine
import RxCodeCore

#if os(macOS)
// MARK: - Streaming Message (isolated view — chatBridge.messages dependency confined to this view)

struct StreamingMessageView: View {
    @Environment(ChatBridge.self) private var chatBridge
    @Environment(WindowState.self) private var windowState
    var onStructureChanged: () -> Void

    var body: some View {
        let messages = chatBridge.messages
        let activeMessages = activeResponseMessages(from: messages)
        Group {
            // Group the entire response so completed and streaming tool calls share
            // one disclosure while text and interactive cards remain separate.
            ForEach(chatMessageGroups(activeMessages, minGroupSize: 1)) { group in
                if group.isTransientGroup {
                    ChatTransientGroupSummaryView(messages: group.messages)
                        .id(group.id)
                        .transition(streamFadeTransition(role: .assistant))
                } else if let message = group.messages.first {
                    ChatMessageBubble(message: message)
                        .id(message.id)
                        .transition(streamFadeTransition(role: message.role))
                }
            }
        }
        .animation(.spring(duration: 0.22, bounce: 0.05), value: activeMessages.map(\.id))
        .onChange(of: messages.count) { _, _ in
            onStructureChanged()
        }
    }

    private func streamFadeTransition(role: Role) -> AnyTransition {
        let anchor: UnitPoint = role == .user ? .bottomTrailing : .bottomLeading
        let insertion: AnyTransition = .opacity.combined(with: .scale(scale: 0.98, anchor: anchor))
            .animation(.spring(duration: 0.22, bounce: 0.08))
        return .asymmetric(insertion: insertion, removal: .identity)
    }

    /// Returns the last consecutive assistant sequence (including streaming turn) while streaming.
    /// Returns an empty array when not streaming so StreamingMessageView renders nothing.
    private func activeResponseMessages(from messages: [ChatMessage]) -> [ChatMessage] {
        guard messages.last?.isStreaming == true else { return [] }
        return chatSuppressPlanReadyFollowups(in: Array(messages[chatStreamingBoundaryIndex(in: messages)...]))
    }
}

// MARK: - Empty Session

struct EmptySessionView: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "bubble.left.and.text.bubble.right")
                .font(.system(size: ClaudeTheme.size(36)))
                .foregroundStyle(ClaudeTheme.textTertiary)

            Text("How can I help you?", bundle: .module)
                .font(.system(size: ClaudeTheme.size(18), weight: .medium))
                .foregroundStyle(ClaudeTheme.textPrimary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

#endif

// MARK: - Streaming Indicator

public struct StreamingIndicatorView: View {
    private let isThinking: Bool
    private let startDate: Date?
    private let agentProvider: AgentProvider
    private let outputTokens: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    public init(isThinking: Bool, startDate: Date? = nil, agentProvider: AgentProvider = .claudeCode, outputTokens: Int = 0) {
        self.isThinking = isThinking
        self.startDate = startDate
        self.agentProvider = agentProvider
        self.outputTokens = outputTokens
    }

    public var body: some View {
        HStack(spacing: 9) {
            Image(systemName: isThinking ? "sparkles" : "ellipsis")
                .font(.system(size: ClaudeTheme.messageSize(14), weight: .semibold))
                .symbolEffect(.breathe, isActive: !reduceMotion && scenePhase == .active)
                .foregroundStyle(ClaudeTheme.accent)
                .frame(width: 28, height: 28)
                .background(ClaudeTheme.accent.opacity(0.11), in: RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)
            if isThinking {
                Text(thinkingLabel)
                    .font(.system(size: ClaudeTheme.messageSize(14), weight: .medium))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                    .transition(.opacity)
            }
            if startDate != nil || outputTokens > 0 {
                metadataView
            }
        }
        .lineLimit(1)
        .padding(.vertical, 4)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: isThinking)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(isThinking ? "\(thinkingLabel) in progress" : "Response in progress")
    }

    private var thinkingLabel: String {
        agentProvider == .codex ? "Reasoning" : "Thinking"
    }

    private var metadataView: some View {
        HStack(spacing: 6) {
            if let startDate {
                InlineElapsedTimeView(startDate: startDate)
            }

            if outputTokens > 0 {
                if startDate != nil {
                    separator
                }
                HStack(spacing: 3) {
                    Text(formatTokenCount(outputTokens))
                        .monospacedDigit()
                        .contentTransition(reduceMotion ? .identity : .numericText(value: Double(outputTokens)))
                    Text("tok", bundle: .module)
                        .foregroundStyle(ClaudeTheme.textTertiary)
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: outputTokens)
            }
        }
        .font(.system(size: ClaudeTheme.messageSize(12), weight: .regular, design: .rounded))
        .foregroundStyle(ClaudeTheme.textSecondary)
    }

    private var separator: some View {
        Text("·")
            .foregroundStyle(ClaudeTheme.textTertiary)
    }

    private func formatTokenCount(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        }
        if count >= 10_000 {
            return "\(count / 1000)k"
        }
        if count >= 1000 {
            return String(format: "%.1fk", Double(count) / 1000.0)
        }
        return "\(count)"
    }
}

/// Compact elapsed-time readout that lives inside the streaming indicator.
/// Uses `mm:ss` for under an hour and falls back to `Xh Ym` for longer runs.
private struct InlineElapsedTimeView: View {
    let startDate: Date
    @State private var elapsed: TimeInterval = 0
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        Text(format(elapsed))
            .monospacedDigit()
            .onAppear { elapsed = Date().timeIntervalSince(startDate) }
            .onReceive(timer) { _ in elapsed = Date().timeIntervalSince(startDate) }
    }

    private func format(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        if total < 3600 {
            return String(format: "%d:%02d", total / 60, total % 60)
        }
        return String(format: "%dh %dm", total / 3600, (total % 3600) / 60)
    }
}

#if os(macOS)
/// Three bouncing dots for compact planning surfaces.
public struct AnimatedDotsView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: Int = 0
    private let timer = Timer.publish(every: 0.22, on: .main, in: .common).autoconnect()

    public init() {}

    public var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<3, id: \.self) { i in
                Circle()
                    .fill(ClaudeTheme.textTertiary)
                    .frame(width: 6, height: 6)
                    .opacity(reduceMotion || phase == i ? 1.0 : 0.35)
                    .scaleEffect(reduceMotion || phase == i ? 1.0 : 0.8)
                    .animation(reduceMotion ? nil : .spring(duration: 0.3, bounce: 0.2), value: phase)
            }
        }
        .onReceive(timer) { _ in
            if !reduceMotion { phase = (phase + 1) % 3 }
        }
    }
}

// MARK: - Elapsed Time

struct ElapsedTimeView: View {
    let startDate: Date
    @State private var elapsed: TimeInterval = 0
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        Text(elapsed.formattedDuration)
            .font(.system(size: ClaudeTheme.size(12), design: .monospaced))
            .foregroundStyle(ClaudeTheme.textTertiary)
            .onAppear {
                elapsed = Date().timeIntervalSince(startDate)
            }
            .onReceive(timer) { _ in
                elapsed = Date().timeIntervalSince(startDate)
            }
    }
}
#endif
