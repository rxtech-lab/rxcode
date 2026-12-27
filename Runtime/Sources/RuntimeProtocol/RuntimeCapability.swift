/// Features implemented by a runtime. A feature never grants access on its own:
/// the paired device must also have the permissions required by the corresponding commands.
public enum RuntimeCapability: String, CaseIterable, Sendable {
    case agents, manageAgents, agentProfiles, agentAvatars, deleteAgents, agentAutomation
    case projects, modifyProjects, taskBoards, modifyTaskBoards, conversations, approvals, previews
    case clients, resources, marketplaceResources, isolation, maintenance, devices, invites

    var permissions: Set<RuntimePermission> {
        switch self {
        case .agents, .projects, .taskBoards: [.projects]
        case .modifyProjects, .modifyTaskBoards: [.projects, .modify]
        case .conversations: [.projects, .execute]
        case .manageAgents, .agentProfiles, .agentAvatars, .deleteAgents, .clients, .resources, .marketplaceResources: [.agents]
        case .agentAutomation: [.projects, .agents, .execute]
        case .approvals: [.approve]
        case .previews: [.previews]
        case .isolation, .maintenance: [.maintenance]
        case .devices, .invites: [.devices]
        }
    }
}

extension RuntimeStatus {
    public func supports(_ feature: RuntimeCapability) -> Bool {
        if let capabilities { return capabilities.contains(feature.rawValue) }
        // Before capability discovery, these were optional extensions to the base protocol.
        switch feature {
        case .agentProfiles, .agentAutomation, .deleteAgents: return agentAutomation == true
        case .isolation: return isolation != nil
        case .invites: return invites == true
        case .agentAvatars, .marketplaceResources, .taskBoards, .modifyTaskBoards: return false
        default: return true
        }
    }

    public func allows(_ feature: RuntimeCapability) -> Bool {
        supports(feature) && permissions.isSuperset(of: feature.permissions)
    }
}
