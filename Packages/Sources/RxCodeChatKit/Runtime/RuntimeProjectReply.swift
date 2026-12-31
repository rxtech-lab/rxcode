import RuntimeProtocol
import RxCodeCore
import SwiftUI

/// Keep Linux tools as data. Local inspectors, MCP apps and generated media
/// controls assume paths and processes on the current device.
struct RuntimeProjectTranscript: View {
    let timeline: [RuntimeRun]
    let machineID: String
    let workspace: RuntimeWorkspace?
    let emptyDescription: String
    let showsDecisions: Bool
    let horizontalPadding: CGFloat

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                ForEach(timeline) { turn in
                    let transcript = turn.projectTranscript
                    Text(turn.submission.prompt)
                        .textSelection(.enabled)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 14))
                        .padding(.leading, 52)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    ForEach(transcript.messages.dropFirst()) { message in
                        RuntimeProjectReply(message: message, machineID: machineID, workspace: workspace,
                                            decisionIDs: showsDecisions ? transcript.decisionIDs : [])
                    }
                }
            }
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, 16)
        }
        .defaultScrollAnchor(.bottom)
        .defaultScrollAnchor(.top, for: .alignment)
        .overlay {
            if timeline.isEmpty {
                ContentUnavailableView(
                    "New Conversation", systemImage: "bubble.left.and.bubble.right",
                    description: Text(emptyDescription)
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

struct RuntimeProjectReply: View {
    let message: ChatMessage
    let machineID: String
    let workspace: RuntimeWorkspace?
    var decisionIDs: Set<String> = []

    var body: some View {
        let base = RuntimeMarkdown.baseURL(workspace)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(message.blocks) { block in
                if let tool = block.toolCall {
                    RuntimeToolRow(tool: tool, isStreaming: message.isStreaming, base: base)
                } else if let text = block.text, decisionIDs.contains(block.id) {
                    Label(text, systemImage: "hand.raised")
                        .font(.caption)
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .padding(.leading, 30)
                } else if let text = block.text {
                    MarkdownContentView(text: RuntimeMarkdown.links(text), baseURL: base)
                }
            }
        }
        .modifier(RuntimeFileLinks(machineID: machineID, workspace: workspace))
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct RuntimeToolRow: View {
    let tool: ToolCall
    let isStreaming: Bool
    let base: URL?
    @State private var showingDetails = false

    static func links(for tool: ToolCall, base: URL?) -> [URL] {
        guard let base, base.scheme == "rxcode-workspace" else { return [] }
        let root = base.path(percentEncoded: false)
        guard root.hasPrefix("/"), root.hasSuffix("/"), root != "/" else { return [] }
        var paths = ["file_path", "path", "filePath"].compactMap { tool.input[$0]?.stringValue }
        paths += tool.input["changes"]?.arrayValue?.compactMap { $0["path"]?.stringValue } ?? []
        var seen = Set<String>()
        return paths.compactMap { path in
            let full = path.hasPrefix("/") ? path : root + path
            guard full.hasPrefix(root), seen.insert(full).inserted,
                  full.dropFirst(root.count).split(separator: "/", omittingEmptySubsequences: false)
                    .allSatisfy({ !["", ".", "..", ".git"].contains($0) && !$0.contains("\0") })
            else { return nil }
            var components = URLComponents()
            components.scheme = base.scheme
            components.path = full
            return components.url
        }
    }

    var body: some View {
        if JSONUITool.matches(tool) {
            JSONUIToolCard(toolCall: tool, isStreaming: isStreaming)
        } else {
            activity
        }
    }

    private var activity: some View {
        let unknown = tool.result == String(localized: "Tool outcome unavailable on this runtime.", bundle: .module)
            || (tool.result == nil && !isStreaming)
        return VStack(alignment: .leading, spacing: 4) {
            Button { showingDetails = true } label: {
                HStack(spacing: 8) {
                    ToolActivityIcon(symbol: ToolCategory(toolName: tool.name).sfSymbol,
                        status: unknown ? nil : ToolActivityStatus(tool: tool, isStreaming: isStreaming), size: 22)
                    ToolActionLabel(tool)
                    if unknown { Text("Outcome unknown") }
                    Image(systemName: "chevron.forward").font(.caption2)
                }
                .font(.callout).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            ForEach(Self.links(for: tool, base: base), id: \.self) { url in
                Link(destination: url) { Label(url.lastPathComponent, systemImage: "doc") }
                    .font(.callout)
            }
        }
        .sheet(isPresented: $showingDetails) {
            ToolCallDetailSheet(toolCall: tool, unknownOutcome: unknown).toolCallDetailSheetPresentation()
        }
        .sensoryFeedback(.selection, trigger: showingDetails) { $1 }
    }
}
