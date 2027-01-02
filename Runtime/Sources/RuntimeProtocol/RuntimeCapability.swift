/// Features implemented by a runtime. A feature never grants access on its own:
/// the paired device must also have the permissions required by the corresponding commands.
public enum RuntimeCapability: String, CaseIterable, Sendable {
    case whatsApp
    case agentTools, agentSharedFiles, fileRanges, agentInvites, voiceCalls
    case conversationHistory, agentFollowUps, agentModelSwitching, agentChatRecovery
    case agentApps, agentLiveBrowser, agentTerminals, toolDetails, permissionModes
    case resourceRevisions, skillBundles, mcpProxy
    case agents, manageAgents, agentProfiles, agentAvatars, agentArtwork, deleteAgents, agentAutomation, agentMemory, agentMemoryDatabase, subagents
    case projects, modifyProjects, taskBoards, modifyTaskBoards, conversations, approvals, previews
    case clients, modelRefresh, resources, marketplaceResources, isolation, maintenance, devices, invites
    case docker, kubernetes, githubAccess

    package var permissions: Set<RuntimePermission> {
        switch self {
        case .agents, .agentArtwork, .projects, .taskBoards, .fileRanges: [.projects]
        case .agentSharedFiles: [.projects, .execute, .modify]
        case .modifyProjects, .modifyTaskBoards, .githubAccess: [.projects, .modify]
        case .agentTools, .toolDetails, .conversationHistory, .agentFollowUps, .agentModelSwitching, .agentChatRecovery,
             .agentLiveBrowser, .agentApps, .conversations, .voiceCalls: [.projects, .execute]
        case .whatsApp: [.projects, .agents, .execute, .modify, .approve]
        // Typing into a terminal can run anything, like approving a command.
        case .agentTerminals: [.projects, .execute, .approve]
        case .modelRefresh: [.status, .execute]
        case .permissionModes: [.execute]
        case .manageAgents, .agentProfiles, .agentAvatars, .deleteAgents, .clients, .resources, .mcpProxy, .marketplaceResources, .resourceRevisions, .skillBundles: [.agents]
        case .agentMemory, .agentMemoryDatabase: [.projects, .agents]
        case .agentAutomation, .subagents: [.projects, .agents, .execute]
        case .approvals: [.approve]
        case .previews: [.previews]
        case .isolation, .maintenance: [.maintenance]
        case .devices, .invites, .agentInvites: [.devices]
        case .docker, .kubernetes: [.status]
        }
    }
}

extension RuntimeStatus {
    public func supports(_ feature: RuntimeCapability) -> Bool {
        if let capabilities { return capabilities.contains(feature.rawValue) }
        // Before capability discovery, these were optional extensions to the base protocol.
        switch feature {
        case .whatsApp, .mcpProxy, .agentTools, .agentSharedFiles, .fileRanges, .resourceRevisions, .skillBundles, .permissionModes, .agentFollowUps,
             .agentModelSwitching, .agentChatRecovery, .agentLiveBrowser, .agentApps, .agentTerminals, .voiceCalls,
             .docker, .kubernetes, .githubAccess: return false
        case .agentProfiles, .agentAutomation, .deleteAgents: return agentAutomation == true
        case .subagents: return subagents == true
        case .isolation: return isolation != nil
        case .invites: return invites == true
        case .agentInvites: return false
        case .toolDetails, .conversationHistory, .agentMemory, .agentMemoryDatabase, .agentAvatars, .agentArtwork, .modelRefresh, .marketplaceResources, .taskBoards, .modifyTaskBoards: return false
        default: return true
        }
    }

    public func allows(_ feature: RuntimeCapability) -> Bool {
        supports(feature) && permissions.isSuperset(of: feature.permissions)
    }
}
