import Foundation
import AgentMemory

/// What a turn may do, decided by who it works for.
public enum AgentToolRole: String, Sendable, Codable, Hashable {
    /// An agent's own conversation: talks, assigns, inspects and contacts the user.
    case mainAgent
    /// A turn doing assigned work. It reports to its main agent, never to the user.
    case helper
    /// An agent answering another agent's request in its own thread. It may work
    /// and assign, but the agent that asked decides whether to contact the user.
    case teammate
    /// A thread the user runs themselves. Nothing is withheld.
    case direct
}

/// Tool limits a provider must apply to one turn.
public struct BackendToolPolicy: Sendable, Equatable {
    public let role: AgentToolRole
    /// Provider-facing names withheld from the turn, such as `mcp__phone__call`.
    public let disallowedTools: [String]
    public let allowsCodexComputerUse: Bool
    /// Group jobs and coordinating agents have a dedicated tool surface.
    public let isolatesClientMCP: Bool
    /// Other people can write to this turn. It keeps its bridge tools only: no commands, files or client tools.
    public let chatOnly: Bool

    public init(role: AgentToolRole = .direct, disallowedTools: [String] = [], allowsCodexComputerUse: Bool = false,
                isGroupTurn: Bool = false, chatOnly: Bool = false) {
        self.role = role
        self.disallowedTools = disallowedTools
        self.allowsCodexComputerUse = allowsCodexComputerUse
        self.isolatesClientMCP = isGroupTurn || chatOnly || role == .mainAgent
        self.chatOnly = chatOnly
    }

    public static let unrestricted = BackendToolPolicy()

    /// Claude Code's own tools a main agent keeps: it can look, not change or run.
    public static let mainAgentClaudeTools = ["Read", "Glob", "Grep", "WebSearch", "WebFetch"]
    /// Claude Code tools that change files, run commands or start agents outside
    /// the job list. Named as well as left out of `--tools`, so a newer CLI that
    /// adds one to its defaults still can't use it.
    public static let mainAgentWithheldClaudeTools = [
        "Bash", "BashOutput", "KillShell", "KillBash", "Edit", "MultiEdit", "Write", "NotebookEdit",
        "Task", "Agent", "Skill", "SlashCommand", "Monitor", "CronCreate", "CronDelete", "EnterWorktree",
    ]
    /// Read-only tools of the built-in local agent.
    public static let mainAgentLocalTools = ["read", "glob", "grep", "list", "webfetch", "websearch", "todowrite", "question"]
}

public extension AgentProvider {
    /// Whether every built-in tool can be withheld from a turn. ACP clients and runtimes run their own.
    var supportsChatOnly: Bool {
        switch self {
        case .claudeCode, .codex, .flowcy, .localAgent: true
        case .acp, .remote: false
        }
    }
}

/// Which of RxCode's own tools each role is offered. The same check runs again
/// when a tool is called.
public enum AgentToolRoles {
    /// Ways to reach the user directly. A helper reports to its main agent instead.
    public static let contactTools: Set<String> = Set([
        IDEToolRegistry.agentNotifyUserTool.name, IDEToolRegistry.callUserTool.name,
        IDEToolRegistry.sendAttachmentTool.name, IDEToolRegistry.agentSendEmailTool.name, "ide__send_notification",
    ]).union(AgentMessagingTool.names)

    /// Tools only a turn doing assigned work can use.
    public static let helperTools: Set<String> = [
        IDEToolRegistry.helperReportTool.name, IDEToolRegistry.helperCheckTool.name,
    ]

    /// Tools only the main agent itself can use.
    static let mainAgentTools: Set<String> = [
        IDEToolRegistry.agentAppsTool.name, IDEToolRegistry.agentSpawnSubagentTool.name, IDEToolRegistry.agentJobsTool.name,
        IDEToolRegistry.agentScheduleTool.name, IDEToolRegistry.agentHooksTool.name,
        IDEToolRegistry.agentRenameTool.name, IDEToolRegistry.agentMenuBarTool.name, IDEToolRegistry.agentContactTool.name,
        IDEToolRegistry.agentSendEmailTool.name,
    ]

    private static let conversationTools = mainAgentTools.union(IDEToolRegistry.browserTools.map(\.name)).union(AgentMessagingTool.names).union(IDEContainerTool.readOnlyNames).union(AgentTerminalTool.ideNames).union([
        IDEToolRegistry.agentMemoryTool.name, IDEToolRegistry.agentNotifyUserTool.name,
        IDEToolRegistry.callUserTool.name, IDEToolRegistry.sendAttachmentTool.name,
        IDEToolRegistry.askUser.name, ConfirmationTool.ideName, JSONUITool.ideName,
        "ide__set_todos", "ide__get_projects", "ide__get_stories",
        "ide__get_threads", "ide__get_thread_messages", "ide__get_thread_detail", "ide__get_tasks",
        "ide__get_task_status", "ide__get_running_jobs", "ide__get_job_output", "ide__get_usage",
        "ide__search_docs", "ide__memory_search", "ide__list_coding_plans", "ide__list_coding_plan_versions",
        "ide__get_coding_plan_version",
    ])

    /// Why `role` may not use `name`, or `nil` when it may.
    public static func denial(of name: String, role: AgentToolRole) -> String? {
        if WhatsAppTools.names.contains(name) { return role == .mainAgent ? nil : "WhatsApp requires a registered main agent." }
        if IDEToolRegistry.memoryDatabaseReadTools.contains(name) { return nil }
        if IDEToolRegistry.memoryDatabaseWriteTools.contains(name) {
            return role == .direct || role == .mainAgent ? nil : "This assignment has read-only access to the agent memory database."
        }
        switch role {
        case .direct:
            return helperTools.contains(name) ? "\(name) is only available while working on an assignment." : nil
        case .mainAgent:
            if !conversationTools.contains(name) {
                return "\(name) does work that belongs to a helper. Assign it with \(IDEToolRegistry.agentSpawnSubagentTool.name)."
            }
            return nil
        case .teammate:
            if contactTools.contains(name) || AgentTerminalTool.ideNames.contains(name) {
                return "Your reply goes to the agent that asked, which decides whether to contact the user."
            }
            return helperTools.contains(name) ? "\(name) is only available to helpers." : nil
        case .helper:
            if contactTools.contains(name) {
                return "Helpers report to their main agent, which decides whether to contact the user. Use \(IDEToolRegistry.helperReportTool.name)."
            }
            return mainAgentTools.contains(name) ? "\(name) belongs to the main agent." : nil
        }
    }
}
