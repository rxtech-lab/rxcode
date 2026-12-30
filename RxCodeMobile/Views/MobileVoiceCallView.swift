import RxAgentManagement
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import RxMobileVoice
import RxMobileVoiceUI
import SwiftUI

extension View {
    /// The paired workspace can itself be a full-screen cover. Present from the
    /// visible workspace so the call controls are reachable from either toolbar.
    func mobileVoiceCallPresentation(isVisible: Bool = true) -> some View {
        modifier(MobileCallPresentation(isVisible: isVisible))
    }
}

private struct MobileCallPresentation: ViewModifier {
    let isVisible: Bool
    private let calls = MobileCallCoordinator.shared
    @State private var callScreenIsUp = false

    private var isPresented: Binding<Bool> {
        Binding(get: { isVisible && calls.showing }, set: {
            if isVisible { calls.showing = $0 }
        })
    }

    func body(content: Content) -> some View {
        presented(content)
            .alert("Voice Call", isPresented: Binding(
                get: { isVisible && !calls.showing && !callScreenIsUp && calls.failure != nil },
                set: { if isVisible && !$0 { calls.failure = nil } }
            )) { Button("OK") {} } message: { Text(calls.failure ?? "") }
    }

    @ViewBuilder
    private func presented(_ content: Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .phone {
            content.fullScreenCover(isPresented: isPresented, onDismiss: { callScreenIsUp = false }) {
                MobileVoiceCallView(calls: calls).onAppear { callScreenIsUp = true }
            }
        } else {
            content.sheet(isPresented: isPresented, onDismiss: { callScreenIsUp = false }) {
                MobileVoiceCallView(calls: calls).mobileSheetPresentation([.large])
                    .onAppear { callScreenIsUp = true }
            }
        }
    }
}

struct MobileVoiceCallButton: View {
    let target: VoiceCallTarget
    let name: String
    let desktop: PairedDesktop
    var agent: AgentHubAgent?
    @EnvironmentObject private var state: MobileAppState
    private let calls = MobileCallCoordinator.shared

    var body: some View {
        MobileCallButton(name: name) {
            let dial: AgentOperations.Handler = { calls.dial(target, name: name, desktop: desktop) }
            if let agent {
                var ops = AgentOperations()
                ops.register(.voiceChat, perform: dial)
                agent.managedAgent(state: state, operations: ops).startVoiceChat()
            } else { dial() }
        }
    }
}

struct MobileCallButton: View {
    let name: String
    var canCall = true
    let dial: () -> Void
    private let calls = MobileCallCoordinator.shared

    var body: some View {
        Button {
            MobileHaptics.buttonTap()
            if calls.current != nil { calls.showing = true } else { dial() }
        } label: {
            Label(calls.current == nil ? "Call" : "Current Call", systemImage: calls.current == nil ? "phone" : "phone.fill")
        }
        .disabled(calls.current == nil && !canCall)
        .accessibilityLabel(accessibilityTitle)
        .accessibilityIdentifier("mobile-voice-call")
    }

    private var accessibilityTitle: Text {
        if calls.current != nil { return Text("Show call with \(calls.title)") }
        return Text("Call \(name)")
    }
}

struct MobileVoiceCallView: View {
    let calls: MobileCallCoordinator
    var runtimes = RuntimeCallHost.shared
    @EnvironmentObject private var state: MobileAppState

    var body: some View {
        RxMobileVoiceUI.MobileVoiceCallView(calls: calls) {
            avatar
        }
    }

    @ViewBuilder
    private var avatar: some View {
        if let contact = runtimes.call?.contact, runtimes.owns(calls.current?.host) {
            // This screen is presented above the views that supply agent looks.
            RemoteAgentAvatar(contact: contact, size: 104)
                .remoteAgentAvatar { $0.mobileAvatar }
                .clipShape(.circle)
        } else if let call = calls.current, let invite = call.invitation {
            let agent = call.host == state.pairedDesktopPubkey ? state.agentHub.agent(for: invite) : nil
            if let avatar = invite.avatar, let id = invite.agentProfileID {
                let picture = MobileAgentPictures.image(avatar.png ?? agent?.avatarPNG, agentID: id, host: call.host)
                MobileAgentAvatar(
                    symbol: avatar.symbol,
                    colorHex: avatar.colorHex,
                    picture: picture,
                    lookID: agent?.profile.petLookId,
                    sprite: MobileAgentPictures.image(agent?.petSpritePNG, agentID: id, host: call.host),
                    activity: agent.map { state.petActivity(for: $0) } ?? .init(),
                    size: 104
                )
            } else if let agent {
                MobileAgentAvatar(profile: agent.profile, agent: agent, state: state, size: 104)
            } else {
                Image(systemName: "sparkles")
            }
        } else {
            Image(systemName: "sparkles")
        }
    }
}

#Preview("Call screen") {
    MobileVoiceCallView(calls: .shared).environmentObject(MobileAppState())
}
