import CryptoKit
import Foundation
import RxCodeCore
import os

extension MCPService {
    struct ToolScope: Sendable, Equatable {
        let agentID: String
        let projectPath: String?
    }

    // The name stays within provider limits and is independent of the server's display name.
    nonisolated static func routedToolName(serverID: UUID, tool: String) -> String {
        let identity = SHA256.hash(data: Data("\(serverID.uuidString):\(tool)".utf8))
            .prefix(12).map { String(format: "%02x", $0) }.joined()
        let label = tool.utf8.prefix(28).map { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) ? byte : 95
        }
        return "mcp_route_\(identity)_\(String(decoding: label, as: UTF8.self))"
    }

    /// Never start external processes, inspect credentials or wait for a refresh
    /// while an agent is initializing its IDE connection.
    func routedTools(in scope: ToolScope) -> [IDETool] {
        agentRecords(agentID: scope.agentID, projectPath: scope.projectPath).isEmpty ? [] : MCPRouter.tools
    }

    func lookupTools(_ operation: String, input: [String: JSONValue], scope: ToolScope) async throws -> JSONValue {
        let filter = input["server"]?.stringValue
        let records = agentRecords(agentID: scope.agentID, projectPath: scope.projectPath)
            .filter { filter == nil || $0.name == filter }
        guard filter == nil || !records.isEmpty else { throw unavailableTool }
        if operation == MCPRouter.get {
            guard filter != nil, let name = input["tool"]?.stringValue, let server = records.first,
                  let entry = await catalogEntry(server, project: scope.projectPath, request: .targeted),
                  let snapshot = entry.snapshot,
                  let descriptor = snapshot.tools.first(where: { $0["name"]?.stringValue == name }),
                  agentRecords(agentID: scope.agentID, projectPath: scope.projectPath).contains(server) else {
                throw unavailableTool
            }
            return ["server": .string(server.name), "tool": .string(name), "descriptor": descriptor,
                    "stale": .bool(entry.stale), "updated": .string(snapshot.updated.ISO8601Format())]
        }
        let offset = Int(exactly: input["offset"]?.numberValue ?? 0) ?? -1
        guard offset >= 0 else { throw IDEToolError.invalidArguments("Expected a nonnegative integer offset.") }
        let words = (input["query"]?.stringValue ?? "").lowercased().split(whereSeparator: \.isWhitespace)
        var results: [(score: Int, server: String, tool: String, summary: String, stale: Bool)] = []
        var pending: [JSONValue] = []
        var unavailable: [JSONValue] = []
        for server in records {
            try Task.checkCancellation()
            guard let entry = await catalogEntry(server, project: scope.projectPath,
                                                request: filter == nil ? .background : .targeted) else {
                unavailable.append(.string(server.name))
                continue
            }
            if entry.error != nil { unavailable.append(.string(server.name)) }
            guard let snapshot = entry.snapshot else {
                if entry.error == nil { pending.append(.string(server.name)) }
                continue
            }
            for descriptor in snapshot.tools {
                guard let name = descriptor["name"]?.stringValue else { continue }
                let summary = descriptor["description"]?.stringValue ?? ""
                let title = "\(server.name) \(name)".lowercased()
                let body = summary.lowercased()
                guard words.allSatisfy({ title.contains($0) || body.contains($0) }) else { continue }
                let score = words.filter { title.contains($0) }.count
                results.append((score, server.name, name, String(summary.prefix(200)), entry.stale))
            }
        }
        guard records == agentRecords(agentID: scope.agentID, projectPath: scope.projectPath)
            .filter({ filter == nil || $0.name == filter }) else { throw unavailableTool }
        results.sort { a, b in
            if a.score != b.score { return a.score > b.score }
            return (a.server, a.tool) < (b.server, b.tool)
        }
        let page = results.dropFirst(offset).prefix(20).map { item -> JSONValue in
            ["server": .string(item.server), "tool": .string(item.tool), "summary": .string(item.summary), "stale": .bool(item.stale)]
        }
        let next = offset + page.count
        return ["tools": .array(page), "pending": .array(pending), "unavailable": .array(unavailable),
                "next_offset": next < results.count ? .number(Double(next)) : .null]
    }

    private var unavailableTool: IDEToolError {
        .notSupported("The MCP server or tool is unavailable. Check its settings and search again.")
    }

    func callRoutedTool(_ name: String, arguments: [String: JSONValue], in scope: ToolScope,
                        validateScope: @escaping @Sendable () async throws -> Void) async throws -> JSONValue {
        let records = agentRecords(agentID: scope.agentID, projectPath: scope.projectPath)
        let record: MCPServerRecord
        let tool: String
        let input: [String: JSONValue]
        if name == MCPRouter.use {
            guard let server = records.first(where: { $0.name == arguments["server"]?.stringValue }),
                  let selected = arguments["tool"]?.stringValue, !selected.isEmpty,
                  let payload = arguments["arguments"]?.objectValue else { throw unavailableTool }
            (record, tool, input) = (server, selected, payload)
        } else {
            // Old transcripts may still address a tool by its original hashed route.
            guard name.hasPrefix("mcp_route_"),
                  let origin = await routedToolOrigin(name, records: records, projectPath: scope.projectPath) else {
                throw unavailableTool
            }
            (record, tool, input) = (origin.0, origin.1, arguments)
        }
        try await validateScope()
        let connection = try await appConnection(for: record, projectPath: scope.projectPath,
                                                 agentID: scope.agentID, validateScope: validateScope)
        return try await connection.callNativeTool(tool, arguments: input, forModel: true)
    }

    nonisolated static func permitsModelCall(_ descriptor: JSONValue) -> Bool {
        guard let visibility = descriptor["_meta"]?["ui"]?["visibility"] else { return true }
        return visibility.arrayValue?.contains(.string("model")) == true
    }

    func routedToolOrigin(_ name: String, records: [MCPServerRecord], projectPath: String?) async -> (MCPServerRecord, String)? {
        if let (id, tool) = routedToolOrigins[name], let record = records.first(where: { $0.stableID == id }) {
            return (record, tool)
        }
        // Resolve a saved tool call after a restart by matching its stable descriptor.
        for record in records where record.isEnabled(for: projectPath) {
            guard let id = record.stableID,
                  let entry = await catalogEntry(record, project: projectPath, request: .targeted),
                  let descriptors = entry.snapshot?.tools,
                  let tool = descriptors.compactMap({ $0["name"]?.stringValue })
                    .first(where: { Self.routedToolName(serverID: id, tool: $0) == name }) else { continue }
            routedToolOrigins[name] = (id, tool)
            return (record, tool)
        }
        return nil
    }
}
