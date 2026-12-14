import Foundation
import RxCodeCore
import os

extension CodexAppServer {
    nonisolated static func ideToolNameForApproval(_ params: [String: JSONValue]) -> String? {
        let serverName = Self.firstString(in: params, keys: ["serverName", "server_name", "server"])
        let request = params["request"]?.objectValue ?? params
        let metadata = request["_meta"]?.objectValue ?? request["meta"]?.objectValue
            ?? params["_meta"]?.objectValue ?? params["meta"]?.objectValue ?? [:]
        guard serverName == "rxcode-ide",
              metadata["codex_approval_kind"]?.stringValue == "mcp_tool_call",
              metadata["codex_requires_user_input"]?.boolValue != true,
              metadata["codex_sensitive_action"]?.boolValue != true else { return nil }
        return metadata["tool_name"]?.stringValue
    }

    /// JSON-RPC request ids restart at 0 in every app-server process, so they
    /// must never key the shared permission queue: a stale entry from an earlier
    /// process would swallow the new request without showing any UI.
    static func permissionToolUseId(params: [String: JSONValue], keys: [String]) -> String {
        firstString(in: params, keys: keys) ?? "codex-request-\(UUID().uuidString)"
    }

    static func isApprovalDecision(_ decision: PermissionDecision) -> Bool {
        if decision == .allow { return true }
        if case .allowAlwaysCommand = decision { return true }
        if case .allowSessionTool = decision { return true }
        if case .allowAndSetMode = decision { return true }
        return false
    }
}
