import Foundation
import RuntimeProtocol

/// An offline copy of the most recent personal conversation. Only the host
/// supplies a resumable session or a permission request after reconnecting.
nonisolated final class RuntimeAgentHistoryCache: Sendable {
    static let shared = RuntimeAgentHistoryCache(root: URL.cachesDirectory.appending(path: "RuntimeAgentHistory"))

    private let root: URL
    // Queue removals behind pending writes, including when a pairing is revoked.
    private let io = DispatchQueue(label: "app.rxlab.rxcode.runtime.agent-history", qos: .utility)

    init(root: URL) {
        self.root = root
    }

    private func directory(_ machine: String) -> URL {
        root.appendingPathComponent(Data(machine.utf8).runtimeDigest, isDirectory: true)
    }

    private func file(_ machine: String, _ agent: UUID) -> URL {
        directory(machine).appendingPathComponent(agent.uuidString + ".json")
    }

    func load(machine: String, agent: RuntimeAgent) async -> [RuntimeRun] {
        await withCheckedContinuation { continuation in
            io.async {
                guard let data = try? Data(contentsOf: self.file(machine, agent.id)),
                      let turns = try? JSONDecoder().decode([RuntimeRun].self, from: data),
                      Self.matches(turns, agent: agent) else {
                    continuation.resume(returning: [])
                    return
                }
                continuation.resume(returning: turns)
            }
        }
    }

    func save(_ turns: [RuntimeRun], machine: String, agent: RuntimeAgent) {
        io.async {
            guard Self.matches(turns, agent: agent) else { return }
            let url = self.file(machine, agent.id)
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(turns.map(Self.displayCopy))
                #if os(iOS)
                try data.write(to: url, options: [.atomic, .completeFileProtection])
                #else
                try data.write(to: url, options: .atomic)
                #endif
            } catch {
                // A cache miss falls back to the host on the next visit.
            }
        }
    }

    func remove(machine: String, agent: UUID) {
        io.async { try? FileManager.default.removeItem(at: self.file(machine, agent)) }
    }

    func remove(machine: String) {
        io.async { try? FileManager.default.removeItem(at: self.directory(machine)) }
    }

    private static func matches(_ turns: [RuntimeRun], agent: RuntimeAgent) -> Bool {
        guard let first = turns.first else { return false }
        var seen = Set<UUID>()
        var previous: UUID?
        for turn in turns {
            let submission = turn.submission
            guard turn.isPersonalAgentMessage, submission.agent == agent.id,
                  submission.provider == agent.provider, submission.model == agent.model,
                  turn.conversationID == first.conversationID, seen.insert(turn.id).inserted,
                  previous == nil || submission.parent == previous else { return false }
            previous = turn.id
        }
        return true
    }

    private static func displayCopy(_ turn: RuntimeRun) -> RuntimeRun {
        var copy = turn
        copy.account = nil
        copy.session = nil
        copy.pending = nil
        // Preserve IDs for incremental history. A tool separates text bubbles,
        // and a structured tool or decision confirms a read on older hosts.
        copy.events = turn.events.map { event in
            let marker = event.kind == .tool && event.tool != nil ? RuntimeToolEvent(id: "", name: "") : nil
            return .init(id: event.id, kind: event.kind, text: event.kind == .text || event.fromUser == true ? event.text : "",
                         tool: marker, fromUser: event.fromUser)
        }
        return copy
    }
}
