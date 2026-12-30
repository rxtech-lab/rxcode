#if os(macOS) || os(Linux)
import Foundation
import RuntimeProtocol

/// The tools that let an agent work in a terminal together with the user.
/// Every host offers the same ones.
public enum TerminalTool: String, CaseIterable, Sendable {
    case open = "terminal_open"
    case read = "terminal_read"
    case send = "terminal_send"
    case ask = "terminal_ask"
    case close = "terminal_close"

    public static let guidance = """
        Use the terminal tools for commands that need a real terminal: password prompts, sign-ins, setup \
        wizards and other interactive programs. The user can watch the terminal live. Operate the program \
        yourself with terminal_send. When only the user can continue, call terminal_ask: "input" for one value \
        such as a password, "choice" for a decision, "sign_in" for a browser sign-in, "takeover" when the \
        user must use the terminal directly. Never ask for a password or code in the chat, and never type one \
        that the user wrote there. Close a terminal when it is no longer needed.
        """

    public var summary: String {
        switch self {
        case .open:
            "Open a live terminal that the user can watch, and run an interactive command in it. Returns the screen."
        case .read:
            "Read the current screen of a terminal. Can wait for new output or for the user's pending answer."
        case .send:
            "Type text and press keys in a terminal, then return the new screen. Text is typed exactly as given, so press enter to submit it. Never use this for passwords or codes: use terminal_ask."
        case .ask:
            "Show the user a request on their Mac and phone, and wait for the answer. An input is typed into the terminal for them, and a secret value is never returned to you. For sign_in, pass the complete sign-in URL from the terminal: the user's browser opens, and a return to localhost reaches the program in the terminal."
        case .close: "Stop the program and close the terminal."
        }
    }

    /// A JSON Schema object.
    public var schema: Data {
        let id = #""terminal_id":{"type":"string","description":"The ID that terminal_open returned."}"#
        let wait = #""wait_seconds":{"type":"number","description":"How long to wait for new output, up to 45. Returns early once the output settles."}"#
        let (properties, required): (String, String) =
            switch self {
            case .open:
                (
                    #""command":{"type":"string","description":"The shell command to run. Omit it for an interactive shell."},"title":{"type":"string","description":"A short name the user sees, such as Sign in to GitHub."},"directory":{"type":"string","description":"The working directory. Defaults to the project."},"# + wait,
                    #""title""#
                )
            case .read:
                (
                    id + "," + wait
                        + #","wait_for_user":{"type":"boolean","description":"Wait for the answer to the pending request."},"history_lines":{"type":"integer","description":"Also return this many lines above the screen, up to 500."}"#,
                    #""terminal_id""#
                )
            case .send:
                (
                    id
                        + #","text":{"type":"string","description":"Text to type first."},"keys":{"type":"array","items":{"type":"string"},"description":"Keys to press after the text, in order: \#(TerminalKey.named.joined(separator: ", "))."},"#
                        + wait, #""terminal_id""#
                )
            case .ask:
                (
                    id
                        + #","kind":{"type":"string","enum":["input","choice","sign_in","takeover"]},"message":{"type":"string","description":"What the user should do and why, in one or two sentences."},"label":{"type":"string","description":"For input: the name of the value, such as Password for deploy@server."},"secret":{"type":"boolean","description":"For input: hide the value. Defaults to true."},"submit":{"type":"boolean","description":"For input: press enter after the value. Defaults to true."},"options":{"type":"array","items":{"type":"string"},"description":"For choice: 2 to 12 options. You receive the chosen one and select it in the terminal."},"url":{"type":"string","description":"For sign_in: the complete https URL."},"code":{"type":"string","description":"For sign_in: the one-time code to enter on the page, if there is one."}"#,
                    #""terminal_id","kind","message""#
                )
            case .close: (id, #""terminal_id""#)
            }
        return Data(#"{"type":"object","properties":{\#(properties)},"required":[\#(required)]}"#.utf8)
    }
}

/// What differs between the machines that run agents.
public struct TerminalToolHost: Sendable {
    public var conversation: String
    /// Builds the process for a command, or an interactive shell, in a directory.
    public var launch: @Sendable (_ command: String?, _ directory: String?) async throws -> TerminalLaunch
    /// Asks for permission. Throws or returns false when the user declines.
    public var approve: @Sendable (TerminalTool, _ detail: String) async throws -> Bool
    /// Tells the user that the agent waits for them.
    public var notify: @Sendable (RuntimeTerminal) async -> Void
    /// How long the agent's client keeps a call open while the user answers.
    public var askSeconds: Double

    public init(
        conversation: String,
        launch: @escaping @Sendable (String?, String?) async throws -> TerminalLaunch,
        approve: @escaping @Sendable (TerminalTool, String) async throws -> Bool = { _, _ in true },
        notify: @escaping @Sendable (RuntimeTerminal) async -> Void = { _ in },
        askSeconds: Double = 50
    ) {
        self.conversation = conversation
        self.launch = launch
        self.approve = approve
        self.notify = notify
        self.askSeconds = askSeconds
    }
}

extension TerminalStore {
    private struct Arguments: Decodable {
        var terminalId: String?
        var command: String?
        var title: String?
        var directory: String?
        var waitSeconds: Double?
        var waitForUser: Bool?
        var historyLines: Int?
        var text: String?
        var keys: [String]?
        var kind: String?
        var message: String?
        var label: String?
        var secret: Bool?
        var submit: Bool?
        var options: [String]?
        var url: String?
        var code: String?
    }

    /// Runs one tool call. Returns text for the agent.
    public func call(_ tool: TerminalTool, arguments: Data, host: TerminalToolHost) async throws -> String {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let input: Arguments
        do { input = try decoder.decode(Arguments.self, from: arguments.isEmpty ? Data("{}".utf8) : arguments) } catch {
            throw RuntimeFailure("The arguments do not match the schema of \(tool.rawValue).")
        }
        if tool == .open { return try await open(input, host) }
        guard let id = input.terminalId.flatMap(UUID.init(uuidString:)) else {
            throw RuntimeFailure("terminal_id is missing or invalid.")
        }
        let session = try await session(id, conversation: host.conversation)
        switch tool {
        case .open: break
        case .read:
            if input.waitForUser == true, let request = await session.pendingOutcome() {
                return try await outcome(of: request, in: session, host: host)
            }
            if let seconds = input.waitSeconds { await session.settle(seconds: seconds) }
            return try await result(session, history: min(max(input.historyLines ?? 0, 0), 500))
        case .send:
            let text = input.text ?? ""
            let keys = input.keys ?? []
            guard !text.isEmpty || !keys.isEmpty else { throw RuntimeFailure("Pass text, keys or both.") }
            if await session.info.request != nil {
                throw RuntimeFailure("The user is answering a request in this terminal. Wait with terminal_read and wait_for_user.")
            }
            let pressed = try await session.press(keys)
            if !text.isEmpty {
                guard try await host.approve(tool, text) else { throw RuntimeFailure("The user declined this input.") }
            }
            let sent = ContinuousClock.now
            // Programs treat text and keys that arrive together as a paste.
            if !text.isEmpty {
                try await session.write(Data(text.utf8))
                if !pressed.isEmpty { try? await Task.sleep(for: .milliseconds(60)) }
            }
            if !pressed.isEmpty { try await session.write(pressed) }
            await session.settle(seconds: input.waitSeconds ?? 3, since: sent)
            return try await result(session)
        case .ask:
            let request = try request(input)
            try await session.ask(request, submits: input.submit ?? true)
            await host.notify(session.info)
            return try await outcome(of: request.id, in: session, host: host)
        case .close:
            await session.stop()
            await session.settle(seconds: 2)
            return try await result(session)
        }
        return ""
    }

    private func open(_ input: Arguments, _ host: TerminalToolHost) async throws -> String {
        let command = input.command.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        guard try await host.approve(.open, command ?? "Open a shell") else {
            throw RuntimeFailure("The user declined to open this terminal.")
        }
        let title = input.title.map { String($0.prefix(80)) } ?? command ?? "Terminal"
        let session = try await open(
            RuntimeTerminal(conversation: host.conversation, title: title, command: command),
            launch: host.launch(command, input.directory))
        await session.settle(seconds: input.waitSeconds ?? 5)
        return try await result(session)
    }

    private func request(_ input: Arguments) throws -> RuntimeTerminalRequest {
        guard let message = input.message?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty else {
            throw RuntimeFailure("message is required.")
        }
        switch input.kind {
        case "takeover": return RuntimeTerminalRequest(kind: .takeover, message: message)
        case "input":
            return RuntimeTerminalRequest(
                kind: .input, message: message, label: input.label, secret: input.secret ?? true)
        case "choice":
            guard let options = input.options, (2...12).contains(options.count) else {
                throw RuntimeFailure("A choice needs 2 to 12 options.")
            }
            return RuntimeTerminalRequest(kind: .choice, message: message, options: options)
        case "sign_in":
            guard let url = input.url.flatMap(URL.init(string:)), LoopbackRedirect.isSignInPage(url) else {
                throw RuntimeFailure("sign_in needs the complete https URL of the sign-in page.")
            }
            return RuntimeTerminalRequest(kind: .signIn, message: message, url: url, code: input.code)
        default: throw RuntimeFailure("kind must be input, choice, sign_in or takeover.")
        }
    }

    private func outcome(of request: UUID, in session: TerminalSession, host: TerminalToolHost) async throws -> String {
        let outcome = await session.wait(for: request, until: .now + .seconds(host.askSeconds))
        switch outcome {
        case .waiting:
            return try await result(
                session, user: "waiting",
                note: "The user has not answered yet. Call terminal_read with wait_for_user to keep waiting.")
        case .replaced: return try await result(session)
        case .ended: return try await result(session, note: "The program ended before the user answered.")
        case .declined: return try await result(session, user: "declined")
        case .chosen(let option): return try await result(session, user: "answered", choice: option)
        case .done:
            await session.settle(seconds: 5, since: session.finished)
            return try await result(session, user: "answered")
        }
    }

    private func result(
        _ session: TerminalSession, history: Int = 0, user: String? = nil, choice: String? = nil, note: String? = nil
    ) async throws -> String {
        let info = await session.info
        let status = info.ended ? "exited" : info.request != nil ? "waiting_for_user" : "running"
        // The ID comes first, so a client that shortens long results keeps it.
        var lines = ["terminal_id: \(info.id.uuidString)", "status: \(status)"]
        if let code = info.exitCode { lines.append("exit_code: \(code)") }
        if let user { lines.append("user: \(user)") }
        if let choice { lines.append("choice: \(choice)") }
        if let note { lines.append("note: \(note)") }
        return (lines + ["screen:", await session.screen(history: history)]).joined(separator: "\n")
    }
}
#endif
