/// Only metadata lookups are eligible for automatic IDE approval.
public enum MCPRouter {
    public static let search = "mcp_search_tools"
    public static let get = "mcp_get_tool"
    public static let use = "mcp_use_tool"
    public static let lookups: Set<String> = [search, get]
    public static func handles(_ name: String) -> Bool {
        lookups.contains(name) || name == use || name.hasPrefix("mcp_route_")
    }

    public static let tools: [IDETool] = [
        IDETool(name: search, description: """
            Search enabled external MCP integrations by server, tool name or purpose. Use an empty query to browse. \
            Results identify each tool by its exact server and tool names. Retry pending servers with the server filter. \
            Use mcp_get_tool for the schema, then mcp_use_tool to run it.
            """, visibility: .alwaysIDEOnly, inputSchema: [
                "type": "object", "properties": [
                    "query": ["type": "string"], "server": ["type": "string"],
                    "offset": ["type": "integer", "minimum": 0]
                ], "additionalProperties": false
            ]),
        IDETool(name: get, description: "Get one external MCP tool's full description, schema and catalog status.",
                visibility: .alwaysIDEOnly, inputSchema: [
                    "type": "object", "properties": ["server": ["type": "string"], "tool": ["type": "string"]],
                    "required": ["server", "tool"], "additionalProperties": false
                ]),
        IDETool(name: use, description: "Invoke the selected external MCP tool once with arguments matching its current input schema.",
                visibility: .alwaysIDEOnly, inputSchema: [
                    "type": "object", "properties": [
                        "server": ["type": "string"], "tool": ["type": "string"],
                        "arguments": ["type": "object", "additionalProperties": true]
                    ], "required": ["server", "tool", "arguments"], "additionalProperties": false
                ])
    ]
}
