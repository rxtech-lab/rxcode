#if os(macOS) || os(Linux)
import Foundation
import RuntimeProtocol
import SwiftTerm

/// One terminal with its program. A screen is kept on the host, so the agent
/// can read it and programs get answers to their queries when nobody watches.
actor TerminalSession {
    enum Outcome: Sendable, Equatable {
        case done
        case chosen(String)
        case declined
        case ended
        case replaced
        /// The user hasn't answered yet. The request stays open.
        case waiting
    }

    private(set) var info: RuntimeTerminal
    private let process: TerminalProcess
    private let exchange: @Sendable (UInt16, Data) async throws -> Data
    private let emulator: SwiftTerm.Terminal
    /// The emulator only keeps a weak reference.
    private let responder: Responder
    /// Recent raw output for people who watch, and how much came before it.
    private var output = Data()
    private var trimmed = 0
    private var lastOutput = ContinuousClock.now
    private var secrets: Set<String> = []
    private var outcomes: [UUID: Outcome] = [:]
    /// When the last request ended.
    private(set) var finished = ContinuousClock.now
    /// Whether the pending value ends with Return.
    private var submits = true
    /// The browser can load another page from the same program after the sign-in returned.
    private var returned: (request: UUID, redirect: LoopbackRedirect, until: Date)?

    private static let outputLimit = 256 * 1024

    private final class Responder: TerminalDelegate {
        let process: TerminalProcess
        init(_ process: TerminalProcess) { self.process = process }
        func send(source: SwiftTerm.Terminal, data: ArraySlice<UInt8>) { process.write(Data(data)) }
    }

    init(_ info: RuntimeTerminal, launch: TerminalLaunch) throws {
        var launch = launch
        launch.environment["TERM"] = "xterm-256color"
        launch.environment["COLORTERM"] = "truecolor"
        for name in ["CI", "NO_COLOR", "COLUMNS", "LINES", "TERM_PROGRAM", "TERM_PROGRAM_VERSION"] {
            launch.environment[name] = nil
        }
        self.info = info
        exchange = launch.exchange
        process = try TerminalProcess(launch, size: info.size)
        responder = Responder(process)
        emulator = Terminal(
            delegate: responder,
            options: TerminalOptions(cols: Int(info.size.columns), rows: Int(info.size.rows), scrollback: 2_000))
    }

    func start() {
        Task {
            for await event in process.events { receive(event) }
        }
    }

    private func receive(_ event: TerminalProcess.Event) {
        switch event {
        case .output(let data):
            lastOutput = .now
            emulator.feed(buffer: Array(data)[...])
            output.append(data)
            if output.count > Self.outputLimit * 5 / 4 {
                let excess = output.count - Self.outputLimit
                trimmed += excess
                output = Data(output.suffix(Self.outputLimit))
            }
        case .ended(let status):
            info.ended = true
            info.exitCode = status
            if let request = info.request { finish(request.id, .ended) }
            secrets = secrets.filter { screen(history: 2_000, redacted: false).contains($0) }
        }
    }

    // MARK: Watching

    /// Raw output for a viewer. One that fell behind gets a cleared screen in
    /// the modes the program currently uses.
    func output(after offset: Int, wait: Bool) async -> RuntimeTerminalReply {
        let deadline = ContinuousClock.now + .seconds(2)
        let (request, size) = (info.request, info.size)
        while wait, offset == trimmed + output.count, !info.ended, info.request == request, info.size == size,
            ContinuousClock.now < deadline
        {
            guard (try? await Task.sleep(for: .milliseconds(40))) != nil else { break }
        }
        var reply = RuntimeTerminalReply(terminals: [info])
        reply.offset = trimmed + output.count
        if offset >= trimmed, offset <= trimmed + output.count {
            reply.output = Data(output.dropFirst(offset - trimmed))
        } else {
            // Start at a line or control sequence, never inside one.
            let start = output.firstIndex { $0 == 10 || $0 == 27 } ?? output.startIndex
            var modes = "\u{1b}c"
            if emulator.isCurrentBufferAlternate { modes += "\u{1b}[?1049h" }
            if emulator.applicationCursor { modes += "\u{1b}[?1h" }
            if emulator.bracketedPasteMode { modes += "\u{1b}[?2004h" }
            reply.output = Data(modes.utf8) + output[start...]
            reply.restarted = true
        }
        return reply
    }

    func resize(_ size: RuntimeTerminalSize) throws {
        guard (20...400).contains(size.columns), (5...200).contains(size.rows) else {
            throw RuntimeFailure("Unsupported terminal size")
        }
        guard size != info.size else { return }
        info.size = size
        emulator.resize(cols: Int(size.columns), rows: Int(size.rows))
        process.resize(size)
    }

    func write(_ data: Data) throws {
        guard !info.ended else { throw RuntimeFailure("This terminal has ended.") }
        guard data.count <= 65_536 else { throw RuntimeFailure("The input is too long.") }
        process.write(data)
    }

    func stop() {
        if let request = info.request { finish(request.id, .declined) }
        process.stop()
    }

    // MARK: Reading

    /// The visible screen after `history` earlier lines. Values the user
    /// entered as secrets are masked, also where the screen wraps them.
    func screen(history: Int = 0, redacted: Bool = true) -> String {
        var lines: [String] = []
        let top = emulator.getTopVisibleRow()
        var previous = ""
        for row in max(top - history, 0)..<(top + emulator.rows) {
            let text = text(from: row, to: row)
            // A line that the screen wrapped has no line break before it.
            if !text.isEmpty, !previous.isEmpty, !self.text(from: row - 1, to: row).contains("\n"), let last = lines.popLast() {
                lines.append(last + text)
            } else {
                lines.append(text)
            }
            previous = text
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        var text = lines.joined(separator: "\n")
        if redacted {
            for secret in secrets.sorted(by: { $0.count > $1.count }) {
                text = text.replacingOccurrences(of: secret, with: "[hidden]")
            }
        }
        return text
    }

    private func text(from first: Int, to last: Int) -> String {
        emulator.getText(start: Position(col: 0, row: first), end: Position(col: emulator.cols, row: last))
    }

    /// Waits until a program that answered has been quiet for a moment.
    func settle(seconds: Double, since: ContinuousClock.Instant? = nil) async {
        let started = since ?? .now
        let limit = ContinuousClock.now + .seconds(min(max(seconds, 0), 45))
        while !info.ended, ContinuousClock.now < limit {
            let quiet = lastOutput.duration(to: .now)
            if lastOutput > started, quiet > .milliseconds(400) { return }
            guard (try? await Task.sleep(for: .milliseconds(50))) != nil else { return }
        }
        // The last output can arrive together with the exit.
        if info.ended { try? await Task.sleep(for: .milliseconds(50)) }
    }

    func press(_ keys: [String]) throws -> Data {
        let application = emulator.applicationCursor
        return try keys.reduce(into: Data()) { data, key in
            guard let bytes = TerminalKey.bytes(key, application: application) else {
                throw RuntimeFailure(
                    "Unknown key \"\(key)\". Use one of: \(TerminalKey.named.joined(separator: ", ")).")
            }
            data.append(contentsOf: bytes)
        }
    }

    // MARK: Asking the user

    func ask(_ request: RuntimeTerminalRequest, submits: Bool) throws {
        guard !info.ended else { throw RuntimeFailure("This terminal has ended.") }
        if let current = info.request { finish(current.id, .replaced) }
        self.submits = submits
        info.request = request
    }

    func wait(for request: UUID, until deadline: ContinuousClock.Instant) async -> Outcome {
        while outcomes[request] == nil, info.request?.id == request, ContinuousClock.now < deadline {
            guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { break }
        }
        return outcomes.removeValue(forKey: request) ?? (info.request?.id == request ? .waiting : .replaced)
    }

    /// The answer to a request whose wait ran out earlier.
    func pendingOutcome() -> UUID? { info.request?.id ?? outcomes.keys.first }

    func answer(_ id: UUID, _ answer: RuntimeTerminalAnswer) throws {
        guard let request = info.request, request.id == id else {
            throw RuntimeFailure("This request has already been answered.")
        }
        switch (request.kind, answer) {
        case (_, .declined): finish(id, .declined)
        case (.takeover, .done), (.signIn, .done): finish(id, .done)
        case (.choice, .option(let index)) where request.options.indices.contains(index):
            finish(id, .chosen(request.options[index]))
        case (.input, .text(let text)):
            guard !text.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
                throw RuntimeFailure("The value must be a single line.")
            }
            // Masking a very short value would hide unrelated text.
            if request.secret, text.count >= 4 { secrets.insert(text) }
            // The agent must never receive the value.
            guard !info.ended else { throw RuntimeFailure("This terminal has ended.") }
            finish(id, .done)
            try write(Data(text.utf8) + (submits ? Data([13]) : Data()))
        default: throw RuntimeFailure("This answer does not match the request.")
        }
    }

    func signInReturn(_ id: UUID, _ request: Data) async throws -> Data {
        let redirect: LoopbackRedirect? =
            if let pending = info.request, pending.id == id {
                pending.redirect
            } else if let returned, returned.request == id, returned.until > .now {
                returned.redirect
            } else { nil }
        guard let redirect, let forwarded = redirect.forwarding(request) else {
            throw RuntimeFailure("This sign-in is no longer waiting.")
        }
        let response = try await exchange(redirect.port, forwarded.request)
        if forwarded.path == redirect.path, info.request?.id == id {
            returned = (id, redirect, Date().addingTimeInterval(60))
            finish(id, .done)
        }
        return response
    }

    private func finish(_ id: UUID, _ outcome: Outcome) {
        finished = .now
        if info.request?.id == id { info.request = nil }
        outcomes = [id: outcome]
    }
}
#endif
