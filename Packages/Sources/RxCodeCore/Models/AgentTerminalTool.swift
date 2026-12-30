import Foundation

/// The terminal tools as they appear in a transcript. Opening a terminal and
/// asking the user for something in it are drawn as cards. Reading and typing
/// stay with the agent's other tool activity.
public enum AgentTerminalTool {
    public enum Card: Sendable {
        case opened
        case request
    }

    public static let prefix = "ide__"
    public static let names = ["terminal_open", "terminal_read", "terminal_send", "terminal_ask", "terminal_close"]

    public static let ideNames = Set(names.map { prefix + $0 })

    /// Whether a name is this tool, however the client prefixed it
    /// (`mcp__rxcode-terminal__terminal_open`, `rxcode-ide.ide__terminal_open`…).
    private static func matches(_ name: String, _ tool: String) -> Bool {
        let name = name.lowercased()
        guard name.hasSuffix(tool) else { return false }
        return name.dropLast(tool.count).last.map { !$0.isLetter && !$0.isNumber } ?? true
    }

    public static func card(for call: ToolCall) -> Card? {
        guard !call.isError else { return nil }
        let names = [call.name, call.input["tool"]?.stringValue].compactMap { $0 }
        if names.contains(where: { matches($0, "terminal_open") }) { return .opened }
        if names.contains(where: { matches($0, "terminal_ask") }) { return .request }
        return nil
    }

    /// A raw Codex item carries the arguments under `arguments`.
    public static func argument(_ name: String, of call: ToolCall) -> String? {
        (call.input[name] ?? call.input["arguments"]?.objectValue?[name])?.stringValue
    }

    /// Nil until the terminal has opened.
    public static func terminalID(of call: ToolCall) -> UUID? {
        if let id = argument("terminal_id", of: call) { return UUID(uuidString: id) }
        return value("terminal_id", in: call.result).flatMap(UUID.init(uuidString:))
    }

    /// How the user responded, once the agent has the answer.
    public static func response(to call: ToolCall) -> String? { value("user", in: call.result) }

    /// Results start with `name: value` lines. A client can wrap them in JSON.
    private static func value(_ name: String, in result: String?) -> String? {
        guard let result, let start = result.range(of: name + ": ") else { return nil }
        let value = result[start.upperBound...].prefix { $0.isLetter || $0.isNumber || $0 == "-" }
        return value.isEmpty ? nil : String(value)
    }
}
