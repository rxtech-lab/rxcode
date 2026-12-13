import Foundation
import RxCodeCore
import RxCodeSync

nonisolated struct FlowcyPushDestination: Identifiable, Equatable {
    let id = UUID()
    let projectID: String?
    let taskID: String?
    let storyID: String?
    let agentID: String?

    init?(userInfo: [AnyHashable: Any]) {
        guard userInfo["source"] as? String == "flowcy" else { return nil }
        func identifier(_ raw: Any?) -> String? {
            guard let value = raw as? String, value.utf8.count <= 200,
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
            return value
        }
        let avatar = userInfo["agentAvatar"] as? [String: Any]
        agentID = identifier(userInfo["agentId"]) ?? identifier(avatar?["id"])
        projectID = identifier(userInfo["projectId"])
        taskID = projectID == nil ? nil : identifier(userInfo["taskId"])
        storyID = projectID == nil ? nil : identifier(userInfo["storyId"])
    }
}

/// Classify the tap before handing anything to the remote workspace. Its thread
/// navigator can already be mounted when a banner is tapped.
enum MobilePushDestination: Equatable {
    case pairedAgent(UUID)
    case cloudAgent(String)
    case thread(String, UUID?)
    case flowcy(FlowcyPushDestination)

    init?(userInfo: [AnyHashable: Any], hub: AgentHubSnapshot) {
        if let flowcy = FlowcyPushDestination(userInfo: userInfo) {
            self = flowcy.agentID.map(Self.cloudAgent) ?? .flowcy(flowcy)
            return
        }
        if let id = (userInfo["agentId"] as? String).flatMap(UUID.init) {
            self = .pairedAgent(id)
            return
        }

        let projectID = (userInfo["projectId"] as? String).flatMap(UUID.init)
        let sessionID = userInfo["sessionId"] as? String
        // Legacy paired notifications may only carry a virtual project or session.
        let kind = userInfo["kind"] as? String
        if kind == nil || kind == NotificationPayload.Kind.generic.rawValue || kind == NotificationPayload.Kind.responseComplete.rawValue,
           let agent = hub.agents.first(where: {
               (projectID.map($0.profile.owns(projectId:)) ?? false)
                   || (sessionID != nil && $0.primarySessionId == sessionID)
           }) {
            self = .pairedAgent(agent.id)
            return
        }
        guard let sessionID, !sessionID.isEmpty else { return nil }
        self = .thread(sessionID, projectID)
    }
}
