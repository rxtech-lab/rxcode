#if os(macOS)
import Foundation
import RuntimeProtocol
import RuntimeTerminals
import RxCodeCore

/// The terminals of agents that run on this Mac. They stay open between turns
/// and end with the app.
@MainActor
public final class AgentTerminalCenter {
    public static let shared = AgentTerminalCenter()
    private let store = TerminalStore()

    public static let guidance = TerminalTool.guidance

    public static let tools: [IDETool] = TerminalTool.allCases.map { tool in
        IDETool(
            name: AgentTerminalTool.prefix + tool.rawValue, description: tool.summary, visibility: .alwaysIDEOnly,
            inputSchema: (try? JSONDecoder().decode(JSONValue.self, from: tool.schema)) ?? .object([:]))
    }

    /// Runs one tool call for an agent and returns the text for it.
    public func call(
        _ name: String, arguments: JSONValue, conversation: String, directory: String, askSeconds: Double,
        confirmOpen: @escaping @MainActor (_ command: String) async -> Bool,
        confirmInput: @escaping @MainActor (_ text: String) async -> Bool,
        notify: @escaping @MainActor (RuntimeTerminal) async -> Void
    ) async throws -> String {
        guard let tool = TerminalTool(rawValue: String(name.dropFirst(AgentTerminalTool.prefix.count))) else {
            throw RuntimeFailure("Unknown terminal tool.")
        }
        let host = TerminalToolHost(
            conversation: conversation,
            launch: { command, folder in
                var environment = ProcessInfo.processInfo.environment
                environment["RXCODE_AGENT_TERMINAL"] = "1"
                let folder = folder.map { ($0 as NSString).expandingTildeInPath }
                return TerminalLaunch(
                    executable: "/bin/zsh", arguments: command.map { ["-lc", $0] } ?? ["-l"], environment: environment,
                    directory: folder.map { $0.hasPrefix("/") ? $0 : directory + "/" + $0 } ?? directory)
            },
            approve: { tool, detail in
                tool == .open ? await confirmOpen(detail) : await confirmInput(detail)
            },
            notify: { await notify($0) }, askSeconds: askSeconds)
        return try await store.call(tool, arguments: JSONEncoder().encode(arguments), host: host)
    }

    public func conversations() async -> Set<String> { await store.conversations() }

    /// What a viewer does. `conversations` are the ones this viewer can see.
    public func perform(_ command: RuntimeTerminalCommand, conversations: Set<String>) async throws -> RuntimeTerminalReply {
        if case .list = command {
            var reply = RuntimeTerminalReply()
            for conversation in conversations { reply.terminals += await store.list(conversation: conversation) }
            reply.terminals.sort { $0.created < $1.created }
            return reply
        }
        guard let owner = await store.conversation(of: command), conversations.contains(owner) else {
            throw RuntimeFailure("This terminal is closed.")
        }
        return try await store.perform(command)
    }

    public func close(conversation: String) async { await store.close(conversation: conversation) }
}
#endif
