import SwiftUI
import RxCodeCore

struct ChatTransientGroupSummaryView: View {
    let messages: [ChatMessage]

    private var allToolCalls: [ToolCall] {
        messages.flatMap { $0.blocks.compactMap(\.toolCall) }
    }

    var body: some View {
        let completionTitle = chatActivityCompletion(in: messages)?.displayTitle
        HStack(alignment: .top, spacing: 0) {
            #if os(macOS)
            ChatTransientToolSummaryView(
                tools: allToolCalls,
                isStreaming: messages.contains(where: \.isStreaming),
                completionTitle: completionTitle
            )
            #else
            ToolActivityGroupView(
                tools: allToolCalls,
                isStreaming: messages.contains(where: \.isStreaming),
                completionTitle: completionTitle
            )
            #endif
            Spacer(minLength: 40)
        }
    }
}

public struct ChatTransientToolSummaryView: View {
    let tools: [ToolCall]
    var isStreaming = false
    /// The outcome the agent reported when it finished this activity.
    var completionTitle: String?
    @State private var isExpanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(tools: [ToolCall], isStreaming: Bool = false, completionTitle: String? = nil) {
        self.tools = tools
        self.isStreaming = isStreaming
        self.completionTitle = completionTitle
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                    isExpanded.toggle()
                }
            } label: {
                ToolActivityHeader(tools: tools, isStreaming: isStreaming,
                                   completionTitle: completionTitle, isExpanded: isExpanded)
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("tool-calls-toggle")

            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(tools) { toolCall in
                        ToolResultView(toolCall: toolCall, isMessageStreaming: isStreaming)
                    }
                }
                .padding(.leading, 23)
                .overlay(alignment: .leading) {
                    Capsule().fill(ClaudeTheme.divider).frame(width: 1.5).padding(.leading, 13)
                }
                .transition(.opacity)
            }
        }
    }
}

/// The outcome an agent reports when it finishes a browser or computer-use activity,
/// shown on its own when no tool calls precede it, such as after the user cancels.
struct ActivityCompletionRow: View {
    let directive: AgentDirective

    var body: some View {
        HStack(spacing: 9) {
            ToolActivityIcon(symbol: "checkmark", status: .succeeded)
            Text(verbatim: directive.displayTitle)
                .font(.system(size: ClaudeTheme.messageSize(14), weight: .medium))
                .foregroundStyle(ClaudeTheme.textSecondary)
                .lineLimit(2)
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("activity-completion")
    }
}
