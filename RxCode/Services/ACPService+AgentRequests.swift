import Foundation
import RxCodeCore
import os

extension ACPService {
    nonisolated static func isAskUserPermission(_ params: JSONValue) -> Bool {
        let toolName = IDEToolRegistry.askUser.name
        let toolCall = params.objectValue?["toolCall"]?.objectValue ?? [:]
        if ideToolName(in: toolCall) == toolName { return true }
        let labels = [toolCall["title"]?.stringValue, toolCall["kind"]?.stringValue]
            + (params.objectValue?["options"]?.arrayValue ?? []).map { $0.objectValue?["name"]?.stringValue }
        if labels.contains(where: { $0 == "AskUserQuestion" || $0?.contains(toolName) == true }) { return true }
        // Fall back to the tool's distinctive argument shape.
        let rawInput = toolCall["rawInput"]?.objectValue
        let input = rawInput?["Arguments"]?.objectValue
            ?? rawInput
            ?? toolCall["title"]?.stringValue.flatMap { try? JSONDecoder().decode([String: JSONValue].self, from: Data($0.utf8)) }
        return input?["question"]?.stringValue != nil && input?["options"]?.arrayValue != nil
    }

    private nonisolated static func stripMCPTitlePrefix(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["Tool: ", "MCP Tool: ", "MCP Tool ", "Calling MCP Tool ", "Running MCP Tool "] {
            if trimmed.count >= prefix.count,
               trimmed.prefix(prefix.count).caseInsensitiveCompare(prefix) == .orderedSame {
                return String(trimmed.dropFirst(prefix.count))
            }
        }
        return trimmed
    }

    /// Extracts the unqualified RxCode IDE tool name when an ACP `toolCall`
    /// unambiguously identifies a tool served by `rxcode-ide`.
    nonisolated static func ideToolName(in toolCall: [String: JSONValue]) -> String? {
        let title = toolCall["title"]?.stringValue ?? ""
        let label = stripMCPTitlePrefix(title)

        let rawInput = toolCall["rawInput"]?.objectValue
        let rawServer = rawInput?["ServerName"]?.stringValue
            ?? rawInput?["serverName"]?.stringValue
            ?? rawInput?["server_name"]?.stringValue
        if let rawServer, rawServer != "rxcode-ide" { return nil }

        if let server = toolCall["serverName"]?.stringValue {
            guard server == "rxcode-ide" else { return nil }
            return label.isEmpty ? nil : label
        }

        for prefix in ["rxcode-ide/", "rxcode-ide_", IDEToolRegistry.mcpToolPrefix] where label.hasPrefix(prefix) {
            let name = String(label.dropFirst(prefix.count))
            return name.isEmpty ? nil : name
        }

        // Google Antigravity (`agy acp`) invokes MCP tools through its
        // `call_mcp_tool` wrapper, titling the permission request
        // `MCP Tool <ToolName>` (or `call_mcp_tool`) and carrying
        // `ServerName` and `ToolName` in `rawInput`.
        if let rawInput {
            let rawTool = rawInput["ToolName"]?.stringValue
                ?? rawInput["toolName"]?.stringValue
                ?? rawInput["tool_name"]?.stringValue
            if rawServer == "rxcode-ide", let rawTool, !rawTool.isEmpty {
                let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
                let matchesWrapperTitle = normalizedTitle.isEmpty
                    || normalizedTitle.caseInsensitiveCompare("call_mcp_tool") == .orderedSame
                    || label == rawTool
                if matchesWrapperTitle {
                    return rawTool
                }
            }
        }

        return nil
    }

    nonisolated static func isIDEPermissionExempt(_ toolCall: [String: JSONValue]) -> Bool {
        guard let name = ideToolName(in: toolCall) else { return false }
        return IDEToolRegistry.toolNamesWithoutApproval.contains(name)
    }
}
