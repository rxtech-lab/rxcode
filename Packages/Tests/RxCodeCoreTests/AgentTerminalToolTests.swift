import Foundation
@testable import RxCodeCore
import Testing

struct AgentTerminalToolTests {
    private let id = "7F9C2C55-6B3E-4A37-9E2A-0D3E5C2B7A11"

    @Test(arguments: [
        "terminal_open", "ide__terminal_open", "mcp__rxcode-ide__ide__terminal_open",
        "mcp__rxcode-terminal__terminal_open", "rxcode-terminal.terminal_open"
    ])
    func recognizesOpeningForEveryClient(name: String) {
        #expect(AgentTerminalTool.card(for: ToolCall(id: "1", name: name)) == .opened)
    }

    @Test func recognizesARawCodexItem() {
        let call = ToolCall(id: "1", name: "mcpToolCall", input: [
            "server": .string("rxcode-terminal"), "tool": .string("terminal_ask"),
            "arguments": .object(["terminal_id": .string(id), "message": .string("Enter the passphrase")])
        ])
        #expect(AgentTerminalTool.card(for: call) == .request)
        #expect(AgentTerminalTool.terminalID(of: call)?.uuidString == id)
        #expect(AgentTerminalTool.argument("message", of: call) == "Enter the passphrase")
    }

    @Test(arguments: ["Bash", "ide__terminal_read", "ide__terminal_send", "ide__terminal_close", "reterminal_open"])
    func otherToolsAreNotCards(name: String) {
        #expect(AgentTerminalTool.card(for: ToolCall(id: "1", name: name)) == nil)
    }

    @Test func failedCallsAreNotCards() {
        #expect(AgentTerminalTool.card(for: ToolCall(id: "1", name: "terminal_open", result: "No", isError: true)) == nil)
    }

    @Test func readsTheResultHeader() {
        var call = ToolCall(id: "1", name: "terminal_open")
        #expect(AgentTerminalTool.terminalID(of: call) == nil)
        call.result = "terminal_id: \(id)\nstatus: running\nscreen:\n$ "
        #expect(AgentTerminalTool.terminalID(of: call)?.uuidString == id)
        call.result = #"{"content":[{"type":"text","text":"terminal_id: \#(id)\nstatus: running\nuser: declined\nscreen:\n"}]}"#
        #expect(AgentTerminalTool.terminalID(of: call)?.uuidString == id)
        #expect(AgentTerminalTool.response(to: call) == "declined")
    }

    @Test func onlyTheMainAgentUsesTerminals() {
        for name in AgentTerminalTool.ideNames {
            #expect(AgentToolRoles.denial(of: name, role: .mainAgent) == nil)
            #expect(AgentToolRoles.denial(of: name, role: .teammate) != nil)
        }
    }
}
