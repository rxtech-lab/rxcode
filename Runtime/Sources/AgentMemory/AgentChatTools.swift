import Foundation

/// Portable MCP contracts used by the desktop IDE and the headless host.
public enum AgentChatTools {
    public enum Kind: String, CaseIterable, Sendable {
        case text = "ide__agent_send_text"
        case image = "ide__agent_send_image"
        case attachment = "ide__agent_send_attachment"
        case tapback = "ide__agent_tapback"

        /// Whether the call shows a bubble, so the conversation shows the
        /// typing indicator while it is on its way.
        public var deliversBubble: Bool { self != .tapback }
    }

    /// Every tool name, as RxCode's IDE server offers them.
    public static let names: Set<String> = Set(Kind.allCases.map(\.rawValue))

    /// Days the phone copy of a sent file stays in storage.
    public static let fileRetentionDays = 7

    /// Longest text one bubble carries.
    public static let textLimit = 4000

    /// Reactions the tapback tool accepts; `remove` takes a reaction back.
    public static let reactions = ["love", "like", "dislike", "laugh", "emphasize", "question", "remove"]

    public static let imageLimit = 10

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

    public static let agentSpawnSubagentTool = AgentToolDefinition(
        name: "ide__agent_spawn_subagent",
        description: "Assign work to a helper, which does it in the background in its own thread and reports back to your conversation. Editing files, running commands and tests, and opening pull requests always go through this tool. Pass job_id to send a correction or follow-up to a helper you already assigned; it continues the same work. Pass thread_id to use a thread the user named: it keeps its history, branch, folder and permissions, and a busy thread takes the work next. Pass project_id for a new helper that works in that project. Otherwise a new helper starts in your own folder. Flowcy selects the model from the user’s subagent settings. Returns the job id immediately.",
        inputSchema: object([
            "title": string("Short name shown in the Subagents list. Required for new work."),
            "prompt": string("Complete instructions, or the correction when job_id is given. Include everything the user asked for, with attached file paths."),
            "done_when": string("What must be true for the work to count as finished."),
            "job_id": string("An existing job to correct or continue."),
            "thread_id": string("An existing thread to assign the work to, from ide__get_threads."),
            "project_id": string("A project for a new helper to work in, from ide__get_projects."),
        ], required: ["prompt"])
    )

    public static let agentJobsTool = AgentToolDefinition(
        name: "ide__agent_jobs",
        description: "Inspect and cancel the work you assigned. action=list returns recent jobs with where each one stands; get returns one job with its helper's reports; cancel stops it and clears its future checks. Cancelling work that is still waiting leaves the thread's current work running.",
        inputSchema: object([
            "action": string("list, get or cancel.", enum: ["list", "get", "cancel"]),
            "job_id": string("Job id for get and cancel."),
            "include_finished": boolean("For list: include finished jobs. Defaults to true."),
        ], required: ["action"])
    )

    public static let agentSendTextTool = AgentToolDefinition(
        name: Kind.text.rawValue,
        description: "Send the user one chat message. This is the only way your words reach the user: your plain reply text is never shown to them. Each call shows up as its own chat bubble, like a text in Messages, so keep every message short (usually one sentence, at most two or three) and call this tool several times in a row when you have more to say. Plain text only, except Markdown links and a code block when the code is the point.",
        inputSchema: object([
            "text": string("The message, short like a text message. Blank lines are not split into more bubbles; send another message instead."),
            "reply_to": string("Optional. The exact text of the user's message this one answers, to show it as a quoted reply. Use it only when it would otherwise be unclear what you are answering."),
        ], required: ["text"])
    )

    public static let agentSendImageTool = AgentToolDefinition(
        name: Kind.image.rawValue,
        description: "Send the user one or more image files from this Mac (PNG, JPEG, GIF, HEIC, WebP…) as photos in the chat. Pass absolute paths, or paths relative to your working directory. Several images sent in one call show as one swipeable stack of photos, like an album in Messages, so send related images together in one call instead of one call each. Flowcy keeps a copy, so the files can change or be deleted afterwards. The user's phone downloads an encrypted copy that is kept for 7 days. Send any words about them with ide__agent_send_text.",
        inputSchema: object([
            "paths": .object([
                "type": .string("array"),
                "items": .object(["type": .string("string")]),
                "minItems": .number(1),
                "maxItems": .number(Double(imageLimit)),
                "description": .string("Paths of the image files, in the order to show them. Up to \(imageLimit) images, each up to 25 MB."),
            ]),
            "path": string("Path of a single image file. Use paths for several images."),
        ])
    )

    public static let agentSendAttachmentTool = AgentToolDefinition(
        name: Kind.attachment.rawValue,
        description: "Send the user any file from this Mac (PDF, document, archive, log…) as an attachment in the chat. Pass the file's absolute path, or a path relative to your working directory. Flowcy keeps a copy, so the file can change or be deleted afterwards. The user's phone downloads an encrypted copy that is kept for 7 days. Use ide__agent_send_image for pictures.",
        inputSchema: object([
            "path": string("Path of the file, up to 25 MB."),
        ], required: ["path"])
    )

    public static let agentTapbackTool = AgentToolDefinition(
        name: Kind.tapback.rawValue,
        description: "React to one of the user's messages with a tapback, like in Messages. The reaction appears as a badge on their message. Use it to acknowledge the latest message; when acknowledgment is all a message needs, a tapback alone is the whole reply. reaction=remove takes your reaction back.",
        inputSchema: object([
            "reaction": string("The reaction.", enum: reactions),
            "message": string("The exact text of the user's message you react to, with whitespace collapsed to single spaces. For a message that starts with a reply quote, use only their new text. For a photo, use its label, such as \"Photo 1 in message <uuid>\"."),
        ], required: ["reaction", "message"])
    )

    public static let helperReportTool = AgentToolDefinition(
        name: "ide__assignment_report",
        description: "Tell the main agent you work for something before you finish: an update worth passing on, a question, or a failure that blocks you. It decides whether to involve the user. Your final message is reported automatically, so don't repeat it here.",
        inputSchema: object([
            "kind": string("update, question or failure.", enum: ["update", "question", "failure"]),
            "message": string("What happened or what you need, complete enough to act on."),
        ], required: ["kind", "message"])
    )

    public static let helperCheckTool = AgentToolDefinition(
        name: "ide__assignment_check_later",
        description: "Ask to be woken in this thread later to check on something, such as a build or a review, instead of waiting or polling. The assignment stays open until then. action=schedule needs reason and either in_minutes or at; cancel clears every check you asked for. Finish your turn after scheduling.",
        inputSchema: object([
            "action": string("schedule or cancel.", enum: ["schedule", "cancel"]),
            "in_minutes": number("Minutes from now, at least 1."),
            "at": string("ISO 8601 date-time, instead of in_minutes."),
            "reason": string("What to check, in a few words. Shown to the user."),
            "prompt": string("Optional instructions for yourself at that time."),
        ], required: ["action"])
    )

    public static let projects = AgentToolDefinition(
        name: "ide__get_projects",
        description: "List every project registered in Flowcy. Use to discover sibling projects you may want to read threads from or chat with.",
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([:]),
        ])
    )

    public static let threads = AgentToolDefinition(
        name: "ide__get_threads",
        description: "List or natural-language search chat threads. With `query`, results are ranked by the same on-device embedding search the global search overlay uses and include matched snippets + scores. Without `query`, returns recent threads sorted by updatedAt. Each result includes the AI-generated summary when available.",
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "project_id": .object([
                    "type": .string("string"),
                    "description": .string("Optional UUID to restrict results to a single project. Applied after ranking when `query` is set."),
                ]),
                "query": .object([
                    "type": .string("string"),
                    "description": .string("Optional natural-language query. When set, results are ranked by semantic similarity using on-device embeddings."),
                ]),
                "limit": .object([
                    "type": .string("integer"),
                    "description": .string("Maximum number of threads to return. Default 50, capped at 200."),
                ]),
            ]),
        ])
    )

    public static let messaging = [agentSendTextTool, agentSendImageTool, agentSendAttachmentTool, agentTapbackTool]
    public static let delegation = [projects, threads, agentSpawnSubagentTool, agentJobsTool]
    public static let worker = [helperReportTool, helperCheckTool]
}
