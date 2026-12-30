#if os(macOS) || os(Linux)
import Foundation
import RuntimeProtocol

/// The terminals that agents on this machine have open.
public actor TerminalStore {
    private var sessions: [UUID: TerminalSession] = [:]
    /// Oldest first.
    private var order: [UUID] = []

    private static let conversationLimit = 4
    private static let limit = 24

    public init() {}

    func open(_ info: RuntimeTerminal, launch: TerminalLaunch) async throws -> TerminalSession {
        var running = 0
        var conversationRunning = 0
        var ended: [UUID] = []
        for id in order {
            guard let current = await sessions[id]?.info else { continue }
            if current.ended {
                if current.conversation == info.conversation { ended.append(id) }
            } else {
                running += 1
                if current.conversation == info.conversation { conversationRunning += 1 }
            }
        }
        guard conversationRunning < Self.conversationLimit, running < Self.limit else {
            throw RuntimeFailure("Too many terminals are open. Close one that is no longer needed.")
        }
        // Keep a few finished terminals, so their cards still show the result.
        for id in ended.dropLast(5) { remove(id) }
        let session = try TerminalSession(info, launch: launch)
        await session.start()
        sessions[info.id] = session
        order.append(info.id)
        return session
    }

    func session(_ id: UUID, conversation: String) async throws -> TerminalSession {
        if let session = sessions[id], await session.info.conversation == conversation { return session }
        let open = await list(conversation: conversation).filter { !$0.ended }
        throw RuntimeFailure(
            open.isEmpty
                ? "This terminal is closed. Open a new one."
                : "This terminal is closed. Open terminals: "
                    + open.map { "\($0.id.uuidString) (\($0.title))" }.joined(separator: ", "))
    }

    public func list(conversation: String) async -> [RuntimeTerminal] {
        var result: [RuntimeTerminal] = []
        for id in order {
            if let info = await sessions[id]?.info, info.conversation == conversation { result.append(info) }
        }
        return result
    }

    public func conversations() async -> Set<String> {
        var result: Set<String> = []
        for session in sessions.values { result.insert(await session.info.conversation) }
        return result
    }

    /// The conversation a command is about, so the host can check access to it.
    public func conversation(of command: RuntimeTerminalCommand) async -> String? {
        switch command {
        case .list(let conversation): conversation
        case .output(let id, _, _), .input(let id, _), .resize(let id, _), .answer(let id, _, _),
            .signInReturn(let id, _, _), .close(let id):
            await sessions[id]?.info.conversation
        }
    }

    /// What a person who watches the terminal does.
    public func perform(_ command: RuntimeTerminalCommand) async throws -> RuntimeTerminalReply {
        func session(_ id: UUID) throws -> TerminalSession {
            guard let session = sessions[id] else { throw RuntimeFailure("This terminal is closed.") }
            return session
        }
        switch command {
        case .list(let conversation):
            return RuntimeTerminalReply(terminals: await list(conversation: conversation))
        case .output(let id, let offset, let wait):
            return try await session(id).output(after: offset, wait: wait)
        case .input(let id, let data): try await session(id).write(data)
        case .resize(let id, let size): try await session(id).resize(size)
        case .answer(let id, let request, let answer): try await session(id).answer(request, answer)
        case .signInReturn(let id, let request, let data):
            var reply = RuntimeTerminalReply()
            reply.response = try await session(id).signInReturn(request, data)
            return reply
        case .close(let id): try await session(id).stop()
        }
        return RuntimeTerminalReply()
    }

    public func close(conversation: String) async {
        for terminal in await list(conversation: conversation) {
            await sessions[terminal.id]?.stop()
        }
    }

    public func closeAll() async {
        for session in sessions.values { await session.stop() }
    }

    private func remove(_ id: UUID) {
        sessions[id] = nil
        order.removeAll { $0 == id }
    }
}
#endif
