import Foundation

/// A turn whose messages can come from other people, for example in a WhatsApp group.
/// It can talk and use the MCP servers its owner allowed. The client's own shell and file tools are always off.
/// Commands and files go through `ComputerTool`, if the owner turned them on.
///
/// Every setting fails closed: a client that doesn't know one refuses to start, so nobody gets an answer.
public enum ChatOnly {
    /// ACP clients run their own tools, which nothing outside can turn off.
    public static func supports(_ provider: RuntimeProvider) -> Bool { provider == .claude || provider == .codex }

    /// The only tools of the turn. Each one is limited to the servers the owner allowed.
    public static let bridgeTools: Set<String> = ["mcp_search_tools", "mcp_get_tool", "mcp_use_tool"]
    /// A command may take `ComputerTool.commandLimit`, after its container got ready.
    public static let toolTimeout = 240

    /// `--tools=` removes every built-in tool. `--allowedTools` alone would only skip approvals.
    public static let claudeArguments = ["--tools=", "--disable-slash-commands"]
    /// Keeps the owner's personal CLAUDE.md out of a conversation others can read.
    public static let claudeEnvironment = ["CLAUDE_CODE_DISABLE_CLAUDE_MDS": "1"]

    /// `apply_patch` can't be turned off. The read-only sandbox makes it ask, and the turn refuses.
    public static let codexOverrides = [
        "features.shell_tool=false", "features.unified_exec=false", "features.view_image=false",
        "features.js_repl=false", "web_search=\"disabled\"",
    ]

    /// Client bookkeeping that touches nothing.
    private static let harmless: Set<String> = ["TodoWrite", "ToolSearch", "plan", "todoList", "contextCompaction"]

    /// A last check before an answer leaves the computer, for every call, even a failed one: a command that
    /// fails may have printed a file. A client that changed its tools must not be able to send what it read.
    public static func permits(_ tool: String) -> Bool {
        let name = ["mcp__rxcode-ide__", "mcp__rxcode_ide__"].first(where: tool.hasPrefix).map { String(tool.dropFirst($0.count)) } ?? tool
        return bridgeTools.contains(name) || ComputerTool.names.contains(name) || harmless.contains(name)
    }

    /// Shown when an agent's provider runs its own tools, which nothing outside can turn off.
    public static let unsupported = "This agent can't answer on WhatsApp because its model runs its own tools. Choose a Claude, Codex or Flowcy model."
}
