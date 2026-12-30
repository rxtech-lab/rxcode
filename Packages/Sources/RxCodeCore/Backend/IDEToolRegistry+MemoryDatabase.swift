import Foundation

extension IDEToolRegistry {
    public static let memoryDatabaseReadTools = AgentMemoryTools.readNames
    public static let memoryDatabaseWriteTools = AgentMemoryTools.writeNames
    public static let memoryDatabaseTools = AgentMemoryTools.database.map(IDETool.init)
}

extension IDETool {
    init(_ tool: AgentMemoryTool) {
        self.init(name: tool.name, description: tool.description, visibility: .alwaysIDEOnly, inputSchema: tool.inputSchema)
    }
}
