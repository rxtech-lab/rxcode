import Combine
import OSLog
import RuntimeProtocol
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

extension MobileChatView {
    private var activeAgentRelayTarget: MobileAgentRelayTarget? {
        guard !usesRuntime else { return nil }
        return MobileAgentRelayTarget(
            session: resolvedSessionID, peer: state.pairedDesktopPubkey, account: agentTabActivity?.account,
            producerAccountTag: state.agentHub.agentRelayAccountTag, relayURL: state.relayURL,
            isVisibleAgentChat: isAgentConversation && attachmentAgent != nil && agentTabActivity?.isVisible == true,
            supportsRelay: state.isPaired && state.agentHub.supportsAgentRelay == true && state.client.supportsAgentMessageRelay
        )
    }

    private var subscriptionSession: String? {
        if runtimeAgent != nil { return nil }
        if runtimeChat != nil { return scenePhase == .active ? sessionID : nil }
        guard !MobileDraftSessionID.isDraft(resolvedSessionID), activeAgentRelayTarget == nil else { return nil }
        if isAgentConversation, attachmentAgent != nil, agentTabActivity?.isVisible == false { return nil }
        return resolvedSessionID
    }

    var regularChat: some View {
        activeThreadLayout
            .task(id: visibleAssistantReply) {
                guard let reply = visibleAssistantReply else { return }
                // Coalesce text deltas before reporting the version on screen.
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
                await state.reportAssistantRepliesRead(reply.receipts, to: reply.peer)
            }
            .onDisappear {
                packageScrollRequestTask?.cancel()
                packageScrollRequestTask = nil
                viewportScrollTask?.cancel()
            }
            .navigationBarTitleDisplayMode(.inline)
            .navigationTitle(showsThreadToolbar ? title : "")
            .toolbar {
                if showsThreadToolbar { threadActionsToolbar }
            }
            .task(id: sessionID) {
                guard !usesRuntime else { return }
                AnalyticsService.shared.log(.threadOpened, parameters: [
                    "session_id": sessionID,
                ])
                await runThreadLoadingGate()
            }
            .task(id: subscriptionSession) {
                guard subscriptionSession != nil else { return }
                await source.subscribe(agent: isAgentConversation)
                if !isAgentConversation { await refreshDiffBanner() }
            }
            .task(id: activeAgentRelayTarget) {
                guard let target = activeAgentRelayTarget else { return }
                await state.followAgentRelay(target)
            }
            .onChange(of: isThreadLoadingMessages) { _, isLoading in
                if !usesRuntime { handleThreadLoadingChange(isLoading) }
            }
            .onChange(of: isStreaming) { _, streaming in
                // A finished turn may have edited files — refresh the diff
                // banner so it reflects the latest thread changes.
                guard !isAgentConversation, !streaming else { return }
                Task { await refreshDiffBanner() }
            }
            .sheet(isPresented: $showingQueueSheet) {
                QueuedMessagesSheet(
                    messages: queuedMessages,
                    sendMode: runtimeChat == nil ? state.sessions.first { $0.id == resolvedSessionID }?.queuedSendMode
                        ?? (isStreaming ? .steer : .wait) : .wait,
                    onRemove: removeQueued,
                    onAction: { message, text, interrupt in
                        try await source.editQueued(message.id, text: text, interrupt: interrupt)
                    }
                )
            }
            .sheet(isPresented: $showingRenameSheet) {
                RenameThreadSheet(currentTitle: title) { newTitle in
                    Task { await state.renameThread(sessionID: sessionID, title: newTitle) }
                }
            }
            .sheet(isPresented: $showingTodoSheet) {
                ThreadTodoSheet(
                    threadTitle: title,
                    todos: todos ?? [],
                    summary: threadSummary
                )
            }
            .sheet(isPresented: $showingRunProfiles) {
                if let projectID = currentProjectID {
                    NavigationStack {
                        MobileRunProfilesView(projectID: projectID)
                            .environmentObject(state)
                            .task {
                                await state.refreshFromDesktop(reason: "open_run_profiles")
                            }
                    }
                    .mobileSheetPresentation()
                }
            }
            .sheet(isPresented: $showingChanges) {
                ThreadChangesSheet(sessionID: sessionID)
                    .environmentObject(state)
                    .mobileSheetPresentation([.large])
            }
            .sheet(item: $presentedFileLink) { link in
                if let chat = runtimeChat {
                    chat.session.filePreview(in: chat.workspaceID, link: link)
                } else {
                    MobileRemoteFilePreviewSheet(link: link)
                        .environmentObject(state)
                        .mobileSheetPresentation([.large])
                }
            }
            .jsonUIMiniAppPresentation()
            .environment(\.jsonUIChatHost, usesRuntime ? (runtimeChat?.cardHost ?? inheritedChatHost) :
                state.pairedChatHost(session: resolvedSessionID, agent: attachmentAgent?.id))
            .environment(\.onJSONUIAction) { action in
                guard !usesRuntime else { return }
                MobileHaptics.buttonTap()
                presentedCardDetail = MobileCardDetailTarget(
                    action: action,
                    scope: .macWorkspace,
                    scopeID: state.pairedDesktopPubkey
                )
            }
            .sheet(item: $presentedCardDetail) { target in
                MobileCardDetailSheet(target: target, currentAccountID: nil) {
                    presentedCardDetail = nil
                }
                .environmentObject(state)
            }
            .fullScreenCover(isPresented: $showingBrowser) {
                NavigationStack {
                    MobileInAppBrowserView(
                        initialURL: browserLaunchURL,
                        proxyInfo: state.desktopWebProxy
                    )
                }
            }
            .sheet(item: $presentedQuestion) { question in
                MobileQuestionSheet(
                    request: question,
                    remainingCount: max(0, sessionQuestions.count - 1),
                    onSubmit: { answers in
                        Task { await state.answerQuestion(toolUseID: question.toolUseID, answers: answers) }
                    },
                    onSkipAll: {
                        Task { await state.skipQuestion(toolUseID: question.toolUseID) }
                    }
                )
            }
            .onChange(of: sessionQuestions) { _, questions in
                // A question resolved elsewhere (desktop or another device)
                // should close a now-stale sheet.
                if let presented = presentedQuestion,
                   !questions.contains(where: { $0.toolUseID == presented.toolUseID })
                {
                    presentedQuestion = nil
                }
            }
            .alert(
                presentedConfirmation?.title ?? "",
                isPresented: Binding(
                    get: { presentedConfirmation != nil },
                    set: { if !$0 { presentedConfirmation = nil } }
                ),
                presenting: presentedConfirmation
            ) { confirmation in
                Button(confirmation.confirmLabel, role: confirmation.isDestructive ? .destructive : nil) {
                    respondToConfirmation(confirmation, confirmed: true)
                }
                Button(confirmation.cancelLabel, role: .cancel) {
                    respondToConfirmation(confirmation, confirmed: false)
                }
            } message: { confirmation in
                let source = confirmation.subagent.map { String(localized: "From subagent “\($0.title)”") }
                Text([source, confirmation.message].compactMap { $0 }.joined(separator: "\n\n"))
            }
            .mobileStatusToast($confirmationError)
            .mobileStatusToast($tapbackError)
            .onChange(of: sessionConfirmations) { old, confirmations in
                // A prompt settled elsewhere (desktop or another device) closes
                // the now-stale alert; a newly queued one opens right away.
                if let presented = presentedConfirmation,
                   !confirmations.contains(where: { $0.id == presented.id })
                {
                    presentedConfirmation = nil
                }
                let known = Set(old.map(\.id))
                if presentedConfirmation == nil,
                   let arrived = confirmations.first(where: { !known.contains($0.id) })
                {
                    presentedConfirmation = arrived
                }
            }
            .onAppear {
                if presentedConfirmation == nil {
                    presentedConfirmation = sessionConfirmations.first
                }
            }
            .sheet(item: $presentedPlan) { review in
                PlanSheetView(
                    plan: review.plan,
                    remainingCount: max(0, pendingPlans.count - 1),
                    onSubmit: { toolCallID, action in
                        MobileHaptics.buttonTap()
                        Task {
                            await state.respondToPlanDecision(
                                toolUseID: toolCallID,
                                sessionID: review.sessionID,
                                action: action
                            )
                        }
                        presentedPlan = nil
                    },
                    onClose: { presentedPlan = nil }
                )
                .safeAreaInset(edge: .top, spacing: 0) {
                    if let title = review.subagentTitle {
                        Text("From subagent “\(title)”")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .padding(.horizontal, 20)
                            .padding(.top, 14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .mobileSheetPresentation([.large])
            }
            .onChange(of: pendingPlans) { _, plans in
                // The plan resolved (decided here or on another device) or
                // vanished — close the now-stale sheet.
                guard let presented = presentedPlan else { return }
                if !plans.contains(where: { $0.id == presented.id }) { presentedPlan = nil }
            }
            .confirmationDialog(
                "Archive this thread?",
                isPresented: $showingArchiveConfirm,
                titleVisibility: .visible
            ) {
                Button("Archive", role: .destructive) { performArchive() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Archived threads are hidden from the list. You can still find them on your Mac.")
            }
            .confirmationDialog(
                "Delete this thread?",
                isPresented: $showingDeleteConfirm,
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) { performDelete() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This permanently deletes the thread and all of its messages. This cannot be undone.")
            }
    }
}
