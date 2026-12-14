import SwiftUI
import RxCodeCore
import RxCodeSync
import RxCodeChatKit

struct MobileAgentApps: View {
    @EnvironmentObject private var state: MobileAppState
    let owner: String
    var selected: UUID?

    private var online: Bool {
        guard state.isPaired, state.receivedLiveAgentHub, state.agentHub.apps != nil else { return false }
        switch state.activeConnectionRoute {
        case .connecting, .offline: return false
        default: return true
        }
    }

    var body: some View {
        AgentAppsView(apps: (state.agentHub.apps ?? []).filter { $0.owner == owner },
                      online: online, selected: selected, review: { command in
            guard online else { throw AgentAppError.unavailable }
            var request = AgentRequestPayload(operation: .manageApp)
            request.appCommand = command
            let response = try await state.performAgentRequest(request)
            guard let code = response.appReviewCode, code.id == command.id else { throw AgentAppError.unavailable }
            return code
        }) { command in
            guard online else { throw AgentAppError.unavailable }
            var request = AgentRequestPayload(operation: .manageApp)
            request.appCommand = command
            _ = try await state.performAgentRequest(request, timeout: .seconds(65))
        }
    }
}
