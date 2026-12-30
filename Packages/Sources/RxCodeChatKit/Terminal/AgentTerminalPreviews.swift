#if DEBUG
import RuntimeProtocol
import RxCodeCore
import SwiftUI

/// Sample terminals for previews and visual tests.
@MainActor enum AgentTerminalSample {
    static let password = RuntimeTerminalRequest(
        kind: .input, message: "The registry asks for the password of **deploy**.", label: "Registry password", secret: true)
    static let choice = RuntimeTerminalRequest(
        kind: .choice, message: "Where should I deploy the app?", options: ["Frankfurt", "Singapore", "Virginia"])
    static let signIn = RuntimeTerminalRequest(
        kind: .signIn, message: "Sign in to the cloud account that I should deploy to.",
        url: URL(string: "https://login.example.com/device"), code: "WDJB-MJHT")
    static let takeover = RuntimeTerminalRequest(
        kind: .takeover, message: "Choose the region, then tell me that you’re done.")

    static func model(_ request: RuntimeTerminalRequest?) -> (AgentTerminals, UUID) {
        var terminal = RuntimeTerminal(conversation: "sample", title: "Registry sign-in")
        terminal.request = request
        let model = AgentTerminals()
        model.perform = { [terminal] command in
            var reply = RuntimeTerminalReply(terminals: [terminal])
            if case .output(_, let offset, _) = command {
                let lines = [
                    "\u{1b}[1;32mdeploy@build\u{1b}[0m:\u{1b}[1;34m~/app\u{1b}[0m$ ./deploy --region",
                    "\u{1b}[1mWhere do you want to deploy?\u{1b}[0m",
                    "  \u{1b}[36m❯ Frankfurt\u{1b}[0m", "    Singapore", "    Virginia", ""
                ]
                let screen = Data(lines.joined(separator: "\r\n").utf8)
                reply.output = offset == 0 ? screen : Data()
                reply.offset = screen.count
                if offset > 0 { try await Task.sleep(for: .seconds(1)) }
            }
            return reply
        }
        model.receive([terminal])
        model.presented = nil
        return (model, terminal.id)
    }

    static func sheet(_ request: RuntimeTerminalRequest) -> some View {
        let (model, id) = model(request)
        return AgentTerminalSheet(model: model, presentation: .init(id: id, asksFirst: request.kind != .takeover))
    }

    static func cards() -> some View {
        let request = RuntimeTerminalRequest(kind: .input, message: "Enter the registry password", secret: true)
        let (model, id) = model(request)
        let input: [String: JSONValue] = ["terminal_id": .string(id.uuidString), "kind": .string("input")]
        func ask(_ message: String, result: String? = nil) -> ToolCall {
            ToolCall(id: message, name: "terminal_ask", input: input.merging(["message": .string(message)]) { $1 }, result: result)
        }
        return VStack(spacing: 14) {
            AgentTerminalCard(call: ToolCall(
                id: "open", name: "terminal_open", input: ["title": .string("Registry sign-in")],
                result: "terminal_id: \(id.uuidString)\nstatus: running"))
            AgentTerminalCard(call: ask("Enter the registry password"))
            AgentTerminalCard(call: ask("Enter the one-time code",
                                        result: "terminal_id: \(id.uuidString)\nstatus: running\nuser: answered"))
        }
        .padding()
        .environment(\.agentTerminals, model)
    }
}

#Preview("Password") { AgentTerminalSample.sheet(AgentTerminalSample.password) }
#Preview("Choice") { AgentTerminalSample.sheet(AgentTerminalSample.choice) }
#Preview("Sign in") { AgentTerminalSample.sheet(AgentTerminalSample.signIn) }
#Preview("Live terminal") { AgentTerminalSample.sheet(AgentTerminalSample.takeover) }
#Preview("Cards") { AgentTerminalSample.cards().frame(width: 420) }
#endif
