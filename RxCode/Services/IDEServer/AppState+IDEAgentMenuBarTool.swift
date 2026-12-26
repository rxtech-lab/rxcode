import Foundation
import RxCodeCore

extension AppState {
    func handleAgentMenuBarTool(
        arguments: JSONValue,
        sessionKey: String,
        preferences: AgentMenuBarPreferences = .shared
    ) throws -> JSONValue {
        if let object = arguments.objectValue {
            let unknown = Set(object.keys).subtracting(["enabled", "agent"])
            guard unknown.isEmpty else {
                throw IDEToolError.invalidArguments("Unsupported arguments: \(unknown.sorted().joined(separator: ", ")).")
            }
        }
        if let rawEnabled = arguments["enabled"] {
            guard let enabled = rawEnabled.boolValue else {
                throw IDEToolError.invalidArguments("enabled must be a boolean.")
            }
            preferences.isEnabled = enabled
        }

        if let rawAgent = arguments["agent"] {
            guard let query = rawAgent.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !query.isEmpty else {
                throw IDEToolError.invalidArguments("agent must be a non-empty local agent id or name.")
            }
            guard let match = resolveLocalAgentForMenuBar(query) else {
                throw IDEToolError.invalidArguments("No local agent matches \"\(query)\".")
            }
            preferences.selectedAgentID = match.id
        } else if arguments["enabled"]?.boolValue == true {
            if let owner = agentContext(forSession: sessionKey), owner.role == .conversation {
                preferences.selectedAgentID = owner.agent.id
            } else if preferences.resolvedAgent(in: agentProfiles) == nil, let first = agentProfiles.first {
                preferences.selectedAgentID = first.id
            }
        }

        let resolved = preferences.resolvedAgent(in: agentProfiles)
        return jsonTextResult(.object([
            "enabled": .bool(preferences.isEnabled),
            "selected_agent_id": resolved.map { .string($0.id.uuidString) } ?? .null,
            "selected_agent_name": resolved.map { .string($0.displayName) } ?? .null,
            "unread_count": .number(Double(totalUnreadAgentMessageCount)),
            "available_agents": .array(agentProfiles.map { agent in
                .object([
                    "id": .string(agent.id.uuidString),
                    "name": .string(agent.displayName),
                    "unread_count": .number(Double(unreadAgentMessageCount(for: agent.id))),
                ])
            }),
        ]))
    }

    private func resolveLocalAgentForMenuBar(_ query: String) -> AgentProfile? {
        if let id = UUID(uuidString: query), let match = agentProfile(id: id) {
            return match
        }
        if let exact = agentProfiles.first(where: { $0.displayName.caseInsensitiveCompare(query) == .orderedSame }) {
            return exact
        }
        return agentProfiles.first { $0.name.caseInsensitiveCompare(query) == .orderedSame }
    }
}
