import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

/// A single identity supplies the navigation bar and the empty transcript.
struct MobileAgentIdentity {
    let profile: AgentProfile
    let modelLabel: String
    let avatar: MobileAgentAvatar

    init(agent: AgentHubAgent, state: MobileAppState) {
        profile = agent.profile
        modelLabel = agent.modelLabel
        avatar = MobileAgentAvatar(profile: profile, agent: agent, state: state, size: 40)
    }

    init(contact: RemoteAgentContact, activity: AgentActivity) {
        profile = contact.profile
        modelLabel = contact.modelLabel
        var image = MobileAgentAvatar(preset: profile, remote: contact, size: 40)
        image.activity = .init(activity: activity)
        avatar = image
    }
}

struct MobileAgentIntroduction: View {
    let identity: MobileAgentIdentity

    var body: some View {
        VStack(spacing: 14) {
            identity.avatar.resized(to: 72)
            Text(identity.profile.displayName).font(.title2.bold())
            Group {
                if identity.profile.roleSummary.isEmpty {
                    Text("Say hello to start the conversation.")
                } else {
                    MarkdownContentView(text: identity.profile.roleSummary, style: .rxCodeCompact, expandsHorizontally: false)
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 420)
            if !identity.modelLabel.isEmpty {
                Label(identity.modelLabel, systemImage: "cpu")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
    }
}
