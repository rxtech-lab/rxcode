import Foundation

/// Tools only an agent's own threads see. They are not part of `allTools`;
/// `AppState.ideAvailableTools(forSession:)` adds them for sessions that
/// belong to an agent from the Agents tab.
extension IDEToolRegistry {
    private static func object(_ properties: [String: JSONValue], required: [String] = []) -> JSONValue {
        var schema: [String: JSONValue] = ["type": .string("object"), "properties": .object(properties)]
        if !required.isEmpty { schema["required"] = .array(required.map(JSONValue.string)) }
        return .object(schema)
    }

    private static func string(_ description: String, enum values: [String]? = nil) -> JSONValue {
        var schema: [String: JSONValue] = ["type": .string("string"), "description": .string(description)]
        if let values { schema["enum"] = .array(values.map(JSONValue.string)) }
        return .object(schema)
    }

    private static func number(_ description: String) -> JSONValue {
        .object(["type": .string("number"), "description": .string(description)])
    }

    private static func boolean(_ description: String) -> JSONValue {
        .object(["type": .string("boolean"), "description": .string(description)])
    }

    public static let agentAppsTool = IDETool(
        name: "ide__agent_list_apps",
        description: "List this agent’s saved native apps before creating one. Reopen a match with ide__show_ui, presentation mini_app, app containing only its id, and a short Text spec for older clients.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([:])
    )

    public static let agentMemoryTool = IDETool(AgentMemoryTools.notes)

    public static let agentRenameTool = IDETool(
        name: "ide__agent_rename",
        description: "Change your own display name in Flowcy. The new name appears on your profile and in future conversations.",
        visibility: .alwaysIDEOnly,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object(["name": string("Your new display name.")]),
            "required": .array([.string("name")]),
            "additionalProperties": .bool(false),
        ])
    )

    public static let agentMenuBarTool = IDETool(
        name: "ide__agent_menu_bar",
        description: "Show, hide, or inspect the Flowcy Agent menu bar item in the macOS menu bar, and optionally choose which local agent it displays. Pass enabled=true to turn it on or enabled=false to hide it; omit enabled to inspect current state.",
        visibility: .alwaysIDEOnly,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "enabled": boolean("true to show the Agent menu bar item, false to hide it."),
                "agent": string("Optional local agent id or name to select in the menu bar item. When a local agent enables it without specifying agent, defaults to itself."),
            ]),
            "additionalProperties": .bool(false),
        ])
    )

    public static let agentSpawnSubagentTool = IDETool(AgentChatTools.agentSpawnSubagentTool)

    public static let agentRunBackgroundTaskTool = IDETool(
        name: "ide__agent_run_background_task",
        description: "Run a shell command in the background with /bin/zsh -lc. Returns the job id immediately; you are told in this thread when it exits, with its exit status and output tail. Use it for builds, downloads and long scripts. The command runs with the user's privileges, so never run destructive commands without the user's approval.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "title": string("Short name shown in the jobs list."),
            "command": string("The shell command line."),
            "working_directory": string("Optional absolute folder. Defaults to your working folder."),
            "timeout_seconds": number("Optional limit after which the command is stopped. Defaults to 3600, at most 86400."),
        ], required: ["title", "command"])
    )

    public static let agentJobsTool = IDETool(AgentChatTools.agentJobsTool)

    public static let agentHooksTool = IDETool(
        name: "ide__agent_hooks",
        description: "Choose which Flowcy events you hear about. action=list returns every available hook with what it means, the fields its events carry and whether you follow it; subscribe starts listening to one hook; unsubscribe stops. Each hook is a separate choice, and repeating a choice is harmless. Matching events arrive in your conversation, grouped when several happen together, so don't poll for them. Subscribe when the user asks to be told about something or to have you watch it, and unsubscribe when they no longer want it.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "action": string("list, subscribe or unsubscribe.", enum: ["list", "subscribe", "unsubscribe"]),
            "hook": string("Hook name from action=list, for subscribe and unsubscribe."),
        ], required: ["action"])
    )

    public static let agentScheduleTool = IDETool(
        name: "ide__agent_schedule",
        description: "Manage your own schedules. Each run is handled by a subagent that reports back to you when it finishes. action=list shows them; create needs name, prompt and either cron (five-field, local time) or run_at (ISO 8601, for a one-off); update changes the given fields; delete removes one; run_now starts a run immediately. Only create schedules the user asked for.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "action": string("list, create, update, delete or run_now.", enum: ["list", "create", "update", "delete", "run_now"]),
            "schedule_id": string("Schedule id for update, delete and run_now."),
            "name": string("Short name."),
            "prompt": string("What the subagent should do on each run."),
            "cron": string("Five-field cron expression such as \"0 8 * * 1-5\"."),
            "run_at": string("ISO 8601 date-time for a one-off run, instead of cron."),
            "enabled": boolean("Whether the schedule runs."),
        ], required: ["action"])
    )

    public static let agentContactTool = IDETool(
        name: "ide__agent_contact",
        description: "Work with the other agents the user created in Flowcy. action=list returns your teammates with what each is for and whether it is busy; send asks one teammate (by agent_id or name) to do something. The teammate works on it as itself, with its own memory, model and tools, in a separate thread. Returns a job id immediately; its reply is delivered to your conversation when it finishes, so don't poll.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "action": string("list or send.", enum: ["list", "send"]),
            "agent": string("For send: the teammate's agent_id or name."),
            "title": string("For send: a short name for the request, shown in both agents' activity."),
            "message": string("For send: the complete request, with the context the teammate needs."),
        ], required: ["action"])
    )

    public static let sendAttachmentTool = IDETool(
        name: "send_attachment",
        description: "Send a photo directly in your personal Agent conversation. Pass a readable image in the conversation folder or a photo already attached to this conversation. On success Flowcy posts the photo and optional caption as a chat message. The user can open it on their phone for seven days. Do not paste the image path or repeat the photo in a reply.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "path": string("Path to the photo, relative to the conversation folder or an allowed absolute path."),
            "caption": string("Optional text to show with the photo."),
            "request_id": string("Optional unique identifier for this send. Reuse it when retrying the same send."),
        ], required: ["path"])
    )

    public static let agentSendEmailTool = IDETool(
        name: "ide__agent_send_email",
        description: "Send one plain-text email from your assigned Flowcy mailbox only when the user has requested it. Omit to for the signed-in user's email. Other recipients require confirmation. Do not retry an uncertain send.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "to": string("One recipient email address. Defaults to the signed-in user."),
            "subject": string("Email subject, up to 300 characters."),
            "text": string("Plain-text body, up to 50,000 characters."),
        ], required: ["subject", "text"])
    )

    public static let agentNotifyUserTool = IDETool(
        name: "ide__agent_notify_user",
        description: "Send the user a short message as a notification on their Mac and/or paired phone (whichever they chose in Flowcy's notification settings). Opening it shows your conversation. Use it when something needs their attention while they may be away from the Mac. The message also appears in your conversation. When you are answering a helper's report, at most one message is sent.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "approval_id": string("The approval this message tells the user about, when a helper's report named one."),
            "message": string("The message, up to a few sentences. Markdown is shown as plain text in the notification."),
            "title": string("Optional notification title. Defaults to your name."),
        ], required: ["message"])
    )

    public static let agentSendTextTool = IDETool(AgentChatTools.agentSendTextTool)

    public static let agentSendImageTool = IDETool(AgentChatTools.agentSendImageTool)

    public static let agentSendAttachmentTool = IDETool(AgentChatTools.agentSendAttachmentTool)

    public static let agentTapbackTool = IDETool(AgentChatTools.agentTapbackTool)

    /// Tools the agent talks to the user with in its own conversation.
    public static let agentMessagingTools = [agentSendTextTool, agentSendImageTool, agentSendAttachmentTool, agentTapbackTool]

    public static let callUserTool = IDETool(
        name: "ide__call_user",
        description: "Call the user's iPhone, like a phone call from a person: it rings with the system incoming-call screen, even when the phone is locked. If they answer, you talk by voice in the owning conversation. During a live voice session, an explicitly requested callback returns queued and waits for hangup. Flowcy checks the user's calendar first. When they are in a meeting, or their availability can't be read, the phone doesn't ring and your message is sent instead, so don't send another one. Other results include ringing, messaged and not_sent. A call stops ringing after about 45 seconds if they don't pick up. Call when something is urgent, when talking is clearly easier than texting, or when the user asked you to call. Don't call for routine updates.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "message": string("What to tell the user in one or two sentences. Sent as a message if the phone can't ring now."),
            "approval_id": string("The approval this call is about, when a helper's report named one."),
        ], required: ["message"])
    )

    public static let helperReportTool = IDETool(AgentChatTools.helperReportTool)

    public static let helperCheckTool = IDETool(AgentChatTools.helperCheckTool)

    public static let computerScreenshotTool = IDETool(
        name: "ide__computer_screenshot",
        description: "Take a screenshot of one of the Mac's displays. Returns the image and its pixel size; ide__computer_action coordinates use this pixel space. Lists the displays when there are several.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "display_id": number("Optional display id. Defaults to the main display."),
        ])
    )

    public static let computerActionTool = IDETool(
        name: "ide__computer_action",
        description: "Operate the Mac's mouse and keyboard, then return a fresh screenshot. Coordinates are pixels in the latest ide__computer_screenshot of the same display. Actions: click, double_click, right_click, move, drag (x,y to to_x,to_y), scroll (direction and amount in pixels), type (text), key (a combination like cmd+space, return or ctrl+shift+tab), wait (seconds).",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "action": string("The action.", enum: ["click", "double_click", "right_click", "move", "drag", "scroll", "type", "key", "wait"]),
            "x": number("Horizontal pixel position."),
            "y": number("Vertical pixel position."),
            "to_x": number("Drag end, horizontal pixel."),
            "to_y": number("Drag end, vertical pixel."),
            "direction": string("Scroll direction.", enum: ["up", "down", "left", "right"]),
            "amount": number("Scroll distance in pixels. Defaults to 400."),
            "text": string("Text to type."),
            "keys": string("Key combination for action=key."),
            "seconds": number("Seconds to wait for action=wait, at most 10."),
            "display_id": number("Display the coordinates belong to. Defaults to the main display."),
        ], required: ["action"])
    )

    public static let computerDelegateTool = IDETool(
        name: "ide__computer_delegate",
        description: "Hand one concrete GUI task to the open-source computer-use agent (cua), which sees the screen and operates the mouse and keyboard with its own vision model. Returns its report. Use small, specific tasks and check results before continuing.",
        visibility: .alwaysIDEOnly,
        inputSchema: object([
            "task": string("One concrete task, such as \"open System Settings and turn on Do Not Disturb\"."),
        ], required: ["task"])
    )

    /// Tools for an agent's own threads, by role and computer-use driver. What a
    /// role may not use is left out here and refused again when called.
    public static func agentHubTools(
        isConversation: Bool,
        notifiesPhone: Bool,
        computerUse: AgentComputerUseDriver?,
        hasTeammates: Bool = false,
        canSendAttachments: Bool = false,
        role: AgentToolRole = .direct,
        chatsWithUser: Bool = true
    ) -> [IDETool] {
        var tools = [agentMemoryTool]
        if isConversation {
            if chatsWithUser { tools += agentMessagingTools }
            if chatsWithUser && role == .mainAgent { tools.append(agentSendEmailTool) }
            tools += [agentAppsTool, agentRenameTool, agentSpawnSubagentTool, agentJobsTool, agentScheduleTool, agentHooksTool]
            if hasTeammates { tools.append(agentContactTool) }
            if canSendAttachments { tools.append(sendAttachmentTool) }
        }
        tools.append(agentRunBackgroundTaskTool)
        if notifiesPhone { tools.append(agentNotifyUserTool) }
        switch computerUse {
        case .native: tools += [computerScreenshotTool, computerActionTool]
        case .openSource: tools.append(computerDelegateTool)
        case nil: break
        }
        return tools.filter { AgentToolRoles.denial(of: $0.name, role: role) == nil }
    }

    /// Tools of a turn doing assigned work, whichever project its thread is in.
    public static let helperTools = [helperReportTool, helperCheckTool]

    /// The names of every tool RxCode's server can offer, for clients that need
    /// an allowlist. What a session may really use is decided by RxCode.
    public static var everyToolName: [String] {
        allTools.map(\.name) + memoryDatabaseTools.map(\.name) + agentHubToolNames.sorted() + helperTools.map(\.name) + [callUserTool.name]
    }

    /// Every agent and computer-use tool name, for dispatch.
    public static let agentHubToolNames: Set<String> = Set([
        agentAppsTool.name, agentMemoryTool.name, agentRenameTool.name, agentSpawnSubagentTool.name, agentRunBackgroundTaskTool.name, agentJobsTool.name,
        agentScheduleTool.name, agentHooksTool.name, agentContactTool.name, agentNotifyUserTool.name, computerScreenshotTool.name, computerActionTool.name,
        computerDelegateTool.name, sendAttachmentTool.name, agentSendEmailTool.name,
    ]).union(AgentMessagingTool.names).union(AgentTerminalTool.ideNames)
}
