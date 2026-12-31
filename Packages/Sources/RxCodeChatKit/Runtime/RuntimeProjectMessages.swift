import Foundation
import RuntimeProtocol
import RxCodeCore

extension RuntimeRun {
    /// Keep message and block IDs stable as more events arrive. A project
    /// transcript can show tool activity, unlike a personal-agent conversation.
    public nonisolated var projectMessages: [ChatMessage] {
        projectTranscript.messages
    }

    /// Keep approval metadata separate from assistant prose, even if a reply
    /// contains the exact same words as a runtime decision.
    nonisolated var projectTranscript: (messages: [ChatMessage], decisionIDs: Set<String>) {
        let prompt = ChatMessage(id: submission.id, role: .user,
            blocks: [.text(submission.prompt, id: submission.id.uuidString)], timestamp: created)
        var blocks: [MessageBlock] = []
        var decisionIDs = Set<String>()
        var tools = [String: Int]()
        var text = ""
        var textID = ""
        func flushText() {
            guard !text.isEmpty else { return }
            blocks.append(.text(text, id: textID))
            text = ""
        }
        for event in events {
            let key = "\(id.uuidString)/\(event.id)"
            switch event.kind {
            case .text:
                if text.isEmpty { textID = key }
                text += event.text
            case .tool:
                flushText()
                let unknown = String(localized: "Tool outcome unavailable on this runtime.", bundle: .module)
                guard let detail = event.tool else {
                    blocks.append(.toolCall(ToolCall(id: key, name: event.text, result: unknown)))
                    continue
                }
                let index = tools[detail.id] ?? blocks.count
                var call = ToolCall(id: key, name: detail.name)
                if index < blocks.count, let previous = blocks[index].toolCall { call = previous }
                if let json = detail.inputJSON,
                   let input = try? JSONDecoder().decode([String: JSONValue].self, from: Data(json.utf8)) {
                    call.input = input
                }
                if let failed = detail.failed {
                    call.isError = failed
                    call.result = detail.output ?? detail.name
                } else if !phase.active && call.result == nil { call.result = unknown }
                if index == blocks.count {
                    tools[detail.id] = index
                    blocks.append(.toolCall(call))
                } else {
                    blocks[index] = .toolCall(call)
                }
            case .decision:
                flushText()
                decisionIDs.insert(key)
                blocks.append(.text(event.text, id: key))
            case .status where event.fromUser == true:
                flushText()
                blocks.append(.text("> " + event.text.replacingOccurrences(of: "\n", with: "\n> "), id: key))
            case .changes, .status:
                // Workspace changes are not necessarily attributable to this turn.
                // Phase and pending decisions have dedicated controls.
                break
            }
        }
        flushText()
        if phase == .failed {
            blocks.append(.text(failure ?? String(localized: "The agent couldn’t complete this request.", bundle: .module),
                                id: "\(id.uuidString)/failure"))
        } else if phase == .interrupted {
            blocks.append(.text(String(localized: "Interrupted", bundle: .module), id: "\(id.uuidString)/interrupted"))
        }
        guard !blocks.isEmpty else { return ([prompt], []) }
        let reply = ChatMessage(id: id, role: .assistant, blocks: blocks, isStreaming: phase.active,
                                isResponseComplete: !phase.active, timestamp: created, isError: phase == .failed)
        return ([prompt, reply], decisionIDs)
    }
}
