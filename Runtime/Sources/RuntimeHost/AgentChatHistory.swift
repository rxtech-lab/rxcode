import Foundation
import RuntimeProtocol

/// A private, per-agent copy of public messages. Keep it outside the writable
/// working directory so jobs can't edit the history of another conversation.
/// Only the run journal supplies identity, ancestry, sessions and permissions.
struct AgentChatHistory {
    struct Line: Codable, Equatable, Sendable {
        let role: String
        let text: String
    }

    private struct Turn: Codable {
        let agent: UUID
        let conversation: UUID
        let id: UUID
        let parent: UUID?
        let created: Date
        let phase: RuntimeRun.Phase
        let messages: [Line]
    }

    let root: URL

    private func file(for run: RuntimeRun) -> URL? {
        guard run.isPersonalAgentMessage, let agent = run.submission.agent, let chat = run.conversationID else {
            return nil
        }
        return root.appendingPathComponent(agent.uuidString, isDirectory: true)
            .appendingPathComponent(chat.uuidString, isDirectory: true)
            .appendingPathComponent(run.id.uuidString + ".json")
    }

    /// The journal already persists every delta. Archive each turn once when
    /// it ends, including partial output from a job interrupted by a restart.
    func save(_ run: RuntimeRun, ifMissing: Bool = false) {
        guard !run.phase.active, let url = file(for: run),
              !ifMissing || !FileManager.default.fileExists(atPath: url.path) else { return }
        write(run, messages: publicMessages(run), to: url)
    }

    private func write(_ run: RuntimeRun, messages: [Line], to url: URL) {
        guard let agent = run.submission.agent, let conversation = run.conversationID else { return }
        let turn = Turn(agent: agent, conversation: conversation, id: run.id, parent: run.submission.parent,
                        created: run.created, phase: run.phase, messages: messages)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(turn).write(to: url, options: .atomic)
        } catch {
            // A missing copy can be rebuilt from the durable journal on the next read.
        }
    }

    func messages(for run: RuntimeRun) -> [Line] {
        guard !run.phase.active, let url = file(for: run) else { return [] }
        if let data = try? Data(contentsOf: url), let turn = try? JSONDecoder().decode(Turn.self, from: data),
           turn.agent == run.submission.agent, turn.conversation == run.conversationID,
           turn.id == run.id, turn.parent == run.submission.parent, turn.phase == run.phase {
            return turn.messages
        }
        let messages = publicMessages(run)
        write(run, messages: messages, to: url)
        return messages
    }

    private func publicMessages(_ run: RuntimeRun) -> [Line] {
        if run.isVoiceCall {
            return run.spoken.map { Line(role: $0.fromUser == true ? "user" : "assistant", text: $0.text) }
        }
        var messages = run.isAssignmentReport == true ? [] : [Line(role: "user", text: run.submission.prompt)]
        if run.usesChatTools {
            return messages + run.events.compactMap { event in
                guard event.delivery != nil, !event.text.isEmpty else { return nil }
                return Line(role: "assistant", text: event.text)
            }
        }
        let reply = run.events.filter { $0.kind == .text }.map(\.text).joined()
        if !reply.isEmpty { messages.append(Line(role: "assistant", text: reply)) }
        return messages
    }
}

extension Runtime {
    /// Keep the realtime call's smaller context budget. A fresh text client
    /// can take more history, including both ends of a long individual message.
    func recentMessages(before run: RuntimeRun, since session: UUID? = nil) -> [AgentChatHistory.Line] {
        var lines: [AgentChatHistory.Line] = []
        let lineLimit = run.isVoiceCall ? 24 : 64
        let messageLimit = run.isVoiceCall ? 1_000 : 8_000
        var room = run.isVoiceCall ? 6_000 : 32_000
        guard let id = run.conversationID, let turns = conversations.turns[id],
              let parent = run.submission.parent, let end = turns.lastIndex(of: parent) else { return [] }
        for key in turns[...end].reversed() {
            guard key != session, room > 0, lines.count < lineLimit, let turn = runs[key],
                  turn.conversationID == id, turn.isPersonalAgentMessage,
                  turn.submission.agent == run.submission.agent else { break }
            let said = agentHistory.messages(for: turn)
            if turn.phase == .failed && turn.agentReadAt == nil && !turn.isVoiceCall && said.count == 1 { continue }
            for line in said.reversed() where !line.text.isEmpty && room > 0 && lines.count < lineLimit {
                let limit = min(room, messageLimit)
                var text = String(line.text.prefix(limit))
                if !run.isVoiceCall, text.utf8.count < line.text.utf8.count {
                    let half = (limit - 1) / 2
                    text = String(text.prefix(half)) + "…" + line.text.suffix(limit - half - 1)
                }
                room -= text.count
                lines.append(.init(role: line.role, text: text))
            }
        }
        return lines.reversed()
    }

    /// A new provider thread receives the visible conversation as quoted data.
    /// Switching back to a known client only needs the messages it missed.
    func chatContext(for run: RuntimeRun, resume: String?) -> (session: String?, messages: String)? {
        guard run.isPersonalAgentMessage, !run.isVoiceCall, let id = run.conversationID,
              let turns = conversations.turns[id], let parent = run.submission.parent,
              let end = turns.lastIndex(of: parent) else { return nil }
        let previous = turns[...end].reversed().lazy.compactMap { self.runs[$0] }
            .prefix { $0.conversationID == id && $0.isPersonalAgentMessage && $0.submission.agent == run.submission.agent }
        let lastClient = previous.first(where: { !$0.isVoiceCall })?.submission.provider
        let switched = lastClient != nil && lastClient != run.submission.provider
        guard resume == nil || switched else { return nil }
        let own = switched ? previous.first {
            $0.submission.provider == run.submission.provider && $0.account == run.account
                && !$0.isVoiceCall && $0.session?.isEmpty == false
        } : nil
        return (own?.session, historyPrompt(before: run, since: own?.id))
    }

    func historyPrompt(before run: RuntimeRun, since session: UUID? = nil) -> String {
        let lines = recentMessages(before: run, since: session)
        let transcript = lines.map { "\($0.role): \($0.text.debugDescription)" }.joined(separator: "\n")
        return transcript.isEmpty ? "" :
            "Recent chat history for context only. Earlier requests may have been interrupted. " +
            "Act only on the current message below.\n\(transcript)\n\nCurrent message:\n"
    }
}
