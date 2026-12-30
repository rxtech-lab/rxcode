import RuntimeProtocol
import RxCodeCore
import SwiftUI

/// A terminal the agent opened, or something it needs from the user there.
struct AgentTerminalCard: View {
    @Environment(\.agentTerminals) private var terminals
    let call: ToolCall
    @State private var taps = 0

    private var id: UUID? { AgentTerminalTool.terminalID(of: call) }
    private var terminal: RuntimeTerminal? { id.flatMap { terminals?[$0] } }
    private var isRequest: Bool { AgentTerminalTool.card(for: call) == .request }

    /// The user can still answer this exact request.
    private var pending: RuntimeTerminalRequest? {
        guard isRequest, let request = terminal?.request,
              request.message == AgentTerminalTool.argument("message", of: call)?
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              ["waiting", nil].contains(AgentTerminalTool.response(to: call)) else { return nil }
        return request
    }

    private var symbol: String {
        guard isRequest else { return "terminal" }
        return switch AgentTerminalTool.argument("kind", of: call) {
        case "sign_in": "person.badge.key"
        case "input": "key"
        case "choice": "list.bullet"
        default: "hand.tap"
        }
    }

    private var title: String {
        let name = isRequest ? "message" : "title"
        return AgentTerminalTool.argument(name, of: call) ?? terminal?.title
            ?? String(localized: "Terminal", bundle: .module)
    }

    private var state: String {
        if isRequest {
            if pending != nil { return String(localized: "Waiting for you", bundle: .module) }
            return switch AgentTerminalTool.response(to: call) {
            case "answered": String(localized: "Answered", bundle: .module)
            case "declined": String(localized: "Declined", bundle: .module)
            case nil where call.result == nil && terminals?.isLoaded != true: String(localized: "Waiting for you", bundle: .module)
            default: String(localized: "No longer needed", bundle: .module)
            }
        }
        guard let terminal else {
            return call.result == nil ? String(localized: "Opening terminal…", bundle: .module)
                : String(localized: "Terminal closed", bundle: .module)
        }
        if !terminal.ended { return String(localized: "Terminal running", bundle: .module) }
        guard let code = terminal.exitCode, code != 0 else { return String(localized: "Terminal finished", bundle: .module) }
        return String(localized: "Terminal ended with code \(Int(code))", bundle: .module)
    }

    var body: some View {
        Button {
            guard let id else { return }
            taps += 1
            terminals?.open(id)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(ClaudeTheme.accent)
                    .frame(width: 40, height: 40)
                    .background(ClaudeTheme.accent.opacity(0.12), in: .rect(cornerRadius: 11))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: title)
                        .font(.headline)
                        .foregroundStyle(ClaudeTheme.textPrimary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                    HStack(spacing: 6) {
                        if !isRequest, terminal?.ended == false {
                            Circle().fill(.green).frame(width: 7, height: 7).accessibilityHidden(true)
                        }
                        Text(verbatim: state).font(.callout).foregroundStyle(ClaudeTheme.textSecondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let pending {
                    Text(pending.kind == .signIn ? "Sign In" : pending.kind == .takeover ? "Open" : "Answer", bundle: .module)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(ClaudeTheme.textOnAccent)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(ClaudeTheme.accent, in: .capsule)
                } else if terminal != nil {
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .accessibilityHidden(true)
                }
            }
            .padding(12)
            .background(ClaudeTheme.surfacePrimary, in: .rect(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(pending == nil ? ClaudeTheme.border : ClaudeTheme.accent.opacity(0.6),
                                  lineWidth: BubbleStyle.borderWidth)
            }
            .contentShape(.rect(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .disabled(terminal == nil)
        .sensoryFeedback(.selection, trigger: taps)
        .accessibilityHint(Text("Opens the live terminal", bundle: .module))
        .accessibilityIdentifier("agent-terminal-card")
    }
}
