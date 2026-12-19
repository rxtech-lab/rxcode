import Testing
@testable import RxCodeCore

@Suite("Kubernetes and Docker MCP tools")
struct IDEContainerToolTests {
    @Test("IDE providers discover each tool exactly once", arguments: [AgentProvider.claudeCode, .codex, .acp, .localAgent])
    func discovery(provider: AgentProvider) throws {
        let tools = IDEToolRegistry.tools(for: provider.staticCapabilities, provider: provider)
        for tool in IDEContainerTool.allCases {
            let matches = tools.filter { $0.name == tool.rawValue }
            #expect(matches.count == 1)
            let schema = try #require(matches.first?.inputSchema)
            #expect(schema["additionalProperties"] == .bool(false))
            #expect(schema["type"] == .string("object"))
            #expect(IDEToolRegistry.skipsApproval(forQualifiedName: IDEToolRegistry.mcpToolPrefix + tool.rawValue))
        }
    }

    @Test("Only lookups are read-only and visible to coordinating agents")
    func policy() {
        for tool in IDEContainerTool.allCases {
            let readOnly = ![IDEContainerTool.workload, .helmInstall, .container].contains(tool)
            #expect(IDEToolRegistry.readOnlyToolNames.contains(tool.rawValue) == readOnly)
            #expect((AgentToolRoles.denial(of: tool.rawValue, role: .mainAgent) == nil) == readOnly)
            #expect(AgentToolRoles.denial(of: tool.rawValue, role: .direct) == nil)
        }
    }
}
