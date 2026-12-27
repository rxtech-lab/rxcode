import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

struct MobileAgentIntroduction<Avatar: View>: View {
    let profile: AgentProfile
    let modelLabel: String
    let greeting: LocalizedStringKey
    @ViewBuilder let avatar: () -> Avatar

    var body: some View {
        VStack(spacing: 14) {
            avatar()
            Text(profile.displayName).font(.title2.bold())
            Group {
                if profile.roleSummary.isEmpty {
                    Text(greeting)
                } else {
                    MarkdownContentView(text: profile.roleSummary, style: .rxCodeCompact, expandsHorizontally: false)
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 420)
            if !modelLabel.isEmpty {
                Label(modelLabel, systemImage: "cpu")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
    }
}

struct MobileAgentFirstMessageView: View {
    @EnvironmentObject private var state: MobileAppState
    @Environment(MobileCloudState.self) private var cloud
    let agent: AgentHubAgent
    let onStarted: (String) -> Void
    @State private var attachment = MobileAgentAttachmentDraft()
    @State private var text = ""
    @State private var selectedProjectMentions: [ProjectMentionSelection] = []
    @State private var sending = false

    private var projectCandidates: [ProjectMentionCandidate] {
        guard cloud.projectSearchAccountID == nil else { return [] }
        return ProjectMentionCandidate.from(projects: state.projects, scopeID: state.pairedDesktopPubkey)
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 0) {
            let pendingTexts = state.agentOutbox.messages(for: agent.id)
            if pendingTexts.isEmpty {
                introduction
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        introduction
                            .padding(.vertical, 32)
                        ForEach(pendingTexts) { MobileAgentOutboxRow(outbox: state.agentOutbox, messageID: $0.id) }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                }
                .defaultScrollAnchor(.bottom)
            }
            if attachment.pending != nil {
                MobileAgentPendingSendRow(state: state, draft: attachment, onDelivered: onStarted)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
        .safeAreaBar(edge: .bottom) { composer }
        .mobileProjectMentionOverlay()
        .mobileAttachmentFeedback(attachment)
    }

    private var introduction: some View {
        MobileAgentIntroduction(
            profile: agent.profile, modelLabel: agent.modelLabel,
            greeting: "Say hello to start the conversation. It carries on between your Mac and this phone."
        ) {
            MobileAgentAvatar(profile: agent.profile, agent: agent, state: state, size: 72)
        }
    }

    private var composer: some View {
        MobileInputBar(
            text: $text, isStreaming: false, onSend: { _ in send() }, onStop: {},
            canSendWithoutText: attachment.hasAttachments, clearsTextOnSend: false,
            attachmentDraft: attachment, projectCandidates: projectCandidates,
            projectSearchAccountID: cloud.projectSearchAccountID,
            selectedProjectMentions: $selectedProjectMentions,
            sendEnabled: !sending, fieldIdentifier: "agent-first-message-composer"
        )
        .disabled(sending)
    }

    private func send() {
        let message = trimmed
        guard !sending, !attachment.isPreparing, !message.isEmpty || !attachment.files.isEmpty else { return }
        let reconciled = ProjectMentionMatcher.reconcileSelections(selectedProjectMentions, in: message)
        let projectIDs = reconciled.filter { $0.scope == .macWorkspace }.compactMap(\.uuid)
        let cloudProjectIDs = reconciled.filter {
            $0.scope == .flowcyAccount && $0.scopeID == cloud.projectSearchAccountID
        }.map(\.id)
        text = ""
        selectedProjectMentions = []
        guard !attachment.files.isEmpty else {
            withAnimation(.spring(duration: 0.3, bounce: 0.1)) {
                state.agentOutbox.send(message, to: agent.id, referencedProjectIDs: projectIDs, referencedCloudProjectIDs: cloudProjectIDs)
            }
            return
        }
        sending = true
        Task {
            // A failure stays on the pending bubble, which offers a retry.
            if let session = try? await attachment.send(caption: message, to: agent, referencedProjectIDs: projectIDs, referencedCloudProjectIDs: cloudProjectIDs, in: state) {
                onStarted(session)
            }
            sending = false
        }
    }
}
