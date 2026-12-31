import AppKit
import RxCodeChatKit
import RxCodeCore
import SwiftUI
import UniformTypeIdentifiers

struct AgentMenuBarPopoverView: View {
    @Bindable var controller: AgentMenuBarController
    let workspaceManager: WorkspaceManager
    @Bindable var preferences: AgentMenuBarPreferences

    @State private var draftText = ""
    @State private var attachments: [Attachment] = []
    @State private var voice = ComposerVoiceSession()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDragOver = false
    @State private var isSending = false
    @State private var errorMessage: String?
    @FocusState private var inputFocused: Bool

    private var appState: AppState { workspaceManager.frontmostAppState }
    private var showsTranscript: Bool { controller.displayedMode == .expanded }

    private var selectedAgent: AgentProfile? {
        preferences.resolvedAgent(in: appState.agentProfiles)
    }

    private var canSend: Bool {
        selectedAgent != nil && !isSending && (
            !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
        )
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        let height = showsTranscript ? controller.expandedHeight : AgentMenuBarController.minimizedHeight
        ZStack(alignment: .top) {
            if controller.displayedMode == nil {
                Color.clear
            } else if let agent = selectedAgent {
                agentContent(agent)
            } else {
                emptyAgentsView
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: height, alignment: .bottom)
        .background {
            shape
                .fill(.ultraThinMaterial)
                .overlay(shape.fill(ClaudeTheme.surfacePrimary.opacity(0.24)))
        }
        .clipShape(shape)
        .overlay(
            shape
                .strokeBorder(
                    LinearGradient(
                        colors: [Color.primary.opacity(0.22), Color.primary.opacity(0.08)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.9
                )
        )
        .frame(maxHeight: .infinity, alignment: .top)
        .environment(appState)
        .appThemeForeground()
        .task(id: hydrationKey) {
            await hydrateSelectedAgent()
        }
        .task(id: controller.isPresented) {
            guard controller.isPresented else {
                voice.reset()
                inputFocused = false
                return
            }
            await Task.yield()
            if !Task.isCancelled { inputFocused = true }
        }
        .alert("Couldn’t Send Message", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var hydrationKey: String {
        guard controller.isPresented else { return "" }
        return "\(workspaceManager.frontmostWorkspaceID)-\(selectedAgent?.id.uuidString ?? "none")"
    }

    private func hydrateSelectedAgent() async {
        guard controller.isPresented, let agent = selectedAgent else { return }
        if let summary = appState.agentConversationSummary(agent),
           appState.sessionStates[summary.id]?.messages.isEmpty != false {
            await appState.hydrateSessionIfNeeded(summary: summary, project: appState.agentConversationProject(agent))
        }
        if !Task.isCancelled { controller.syncViewedChatState() }
    }

    // MARK: - Main Content

    private func agentContent(_ agent: AgentProfile) -> some View {
        let sessionID = appState.agentConversationSummary(agent).map { appState.resolveCurrentSessionId($0.id) }
        let messages = sessionID.flatMap { appState.sessionStates[$0]?.messages } ?? []
        return VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                Color.clear
                if showsTranscript {
                    AgentMenuBarTranscript(
                        agentName: agent.displayName,
                        messages: messages,
                        isStreaming: sessionID.flatMap { appState.sessionActivity[$0]?.isStreaming } ?? false,
                        isSending: isSending
                    )
                    .equatable()
                    .id(sessionID)
                    .transition(.opacity)
                } else if let unread = appState.unreadAgentReplies[agent.id] {
                    Button {
                        controller.setExpanded(true)
                    } label: {
                        MarkdownContentView(text: unread.preview.replacingOccurrences(of: "\n", with: " "), style: .rxCodeCompact)
                            .lineLimit(2)
                            .allowsHitTesting(false)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                            .clipped()
                            .padding(.horizontal, 12)
                            .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 15))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(unread.preview)
                    .accessibilityIdentifier("agent-menubar-unread-preview")
                    .help("Scroll down or click to expand conversation")
                    .padding(.horizontal, 12)
                    // Only the bottom of this fixed-height stack is visible when collapsed.
                    .padding(.top, controller.expandedHeight - AgentMenuBarController.minimizedHeight + 48)
                    .transition(.opacity)
                } else {
                    AgentMenuBarPreview(messages: messages.suffix(20))
                        .equatable()
                        .frame(maxHeight: AgentMenuBarController.minimizedHeight - 60)
                        .contentShape(Rectangle())
                        .onTapGesture { controller.setExpanded(true) }
                        .help("Scroll down or click to expand conversation")
                        .transition(.opacity)
                }
            }
            .clipped()
            composerPill(for: agent)
        }
        // Keep the native message list at its final size. Only the bottom-aligned
        // viewport moves, carrying the composer with the lower edge.
        .frame(height: controller.expandedHeight, alignment: .bottom)
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .bottom)
        .overlay(alignment: .top) {
            floatingHeader(agent, sessionID: sessionID)
        }
    }

    // MARK: - Floating Header

    private func floatingHeader(_ agent: AgentProfile, sessionID: String?) -> some View {
        let activity = appState.agentActivity(agent.id)
        let unreadForCurrent = appState.unreadAgentMessageCount(for: agent.id)
        let showingPreview = !showsTranscript && unreadForCurrent > 0
        let identityLayout = showingPreview
            ? AnyLayout(HStackLayout(spacing: 6))
            : AnyLayout(VStackLayout(spacing: -6))
        let otherAgentsHaveUnread = appState.agentProfiles.contains {
            $0.id != agent.id && appState.unreadAgentMessageCount(for: $0.id) > 0
        }

        return HStack(alignment: showingPreview ? .center : .top) {
            leadingHeaderControl(unreadCount: unreadForCurrent)
                .frame(width: 48, alignment: .leading)

            Spacer(minLength: 4)

            identityLayout {
                AgentAvatarView(
                    agent: agent,
                    activity: activity,
                    size: showingPreview ? 34 : 44,
                    animated: !reduceMotion,
                    showsStatus: false
                )
                .id(agent.id)
                .transition(.scale(scale: 0.85).combined(with: .opacity))
                .shadow(color: Color.black.opacity(0.18), radius: 6, y: 2)
                .zIndex(1)

                agentSwitcherPill(agent: agent, hasOtherUnread: otherAgentsHaveUnread)
            }

            Spacer(minLength: 4)

            callButton(for: agent, sessionID: sessionID)
                .frame(width: 48, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.top, showingPreview ? 7 : 10)
        .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: agent.id)
    }

    @ViewBuilder
    private func leadingHeaderControl(unreadCount: Int) -> some View {
        if showsTranscript {
            Button {
                controller.setExpanded(false)
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 34, height: 34)
                    .glassEffect(.regular.interactive(), in: .circle)
            }
            .buttonStyle(.plain)
            .help("Minimize")
            .accessibilityLabel("Minimize")
        } else if unreadCount > 0 {
            Button {
                controller.setExpanded(true)
            } label: {
                Text(AgentMenuBarBadgeFormatter.text(for: unreadCount) ?? "")
                    .font(.system(size: 11, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .frame(minWidth: 22, minHeight: 22)
                    .background(Capsule().fill(Color.red))
            }
            .buttonStyle(.plain)
            .help("Expand to read \(unreadCount) unread messages")
            .accessibilityLabel("Expand, \(unreadCount) unread messages")
        } else {
            Color.clear.frame(width: 34, height: 34)
        }
    }

    private func agentSwitcherPill(agent: AgentProfile, hasOtherUnread: Bool) -> some View {
        Menu {
            ForEach(appState.agentProfiles) { candidate in
                let unread = appState.unreadAgentMessageCount(for: candidate.id)
                Button {
                    controller.selectAgent(candidate.id)
                } label: {
                    let label = unread > 0 ? "\(candidate.displayName) (\(unread))" : candidate.displayName
                    if candidate.id == agent.id {
                        Label(label, systemImage: "checkmark")
                    } else {
                        Text(label)
                    }
                }
            }
            Divider()
            Button(showsTranscript ? "Minimize" : "Expand Conversation",
                   systemImage: showsTranscript ? "chevron.up" : "chevron.down") {
                controller.setExpanded(!controller.isExpanded)
            }
            Button("Open in Flowcy", systemImage: "arrow.up.forward.app") {
                controller.openSelectedAgentInMainWindow()
            }
            Button("Menu Bar Settings…", systemImage: "gearshape") {
                controller.openSettings()
            }
            Divider()
            Button("Hide Menu Bar Item", systemImage: "eye.slash") {
                preferences.isEnabled = false
            }
        } label: {
            HStack(spacing: 5) {
                Text(agent.displayName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if hasOtherUnread {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 6, height: 6)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Switch agent or open menu")
        .accessibilityLabel("Agent: \(agent.displayName)")
    }

    private var hangUpAction: (() -> Void)? {
        // A paired call also runs a thread or pet session. End it through the
        // host so the phone and the local audio session disconnect together.
        if let id = MobileSyncService.shared.voiceCalls.active?.invitation.id {
            return DesktopCallWindow.Owner.paired(id).hangUp
        }
        if let id = DesktopThreadCall.shared.generation {
            return DesktopCallWindow.Owner.thread(id).hangUp
        }
        let pet = PetController.shared
        guard pet.hasVoiceSession else { return nil }
        let generation = pet.voiceStartGeneration
        return {
            Task {
                guard pet.voiceStartGeneration == generation else { return }
                await pet.stopVoice()
            }
        }
    }

    @ViewBuilder
    private func callButton(for agent: AgentProfile, sessionID: String?) -> some View {
        if let hangUp = hangUpAction {
            Button(role: .destructive, action: hangUp) {
                Image(systemName: "phone.down.fill")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.red, in: .circle)
                    .glassEffect(.regular.tint(.red).interactive(), in: .circle)
            }
            .buttonStyle(.plain)
            .help("Hang Up")
            .accessibilityLabel("Hang Up")
            .accessibilityIdentifier("agent-menubar-hang-up")
        } else {
            let target = sessionID.flatMap { DesktopThreadCall.shared.target(for: $0, app: appState) }
            Button {
                guard let target else { return }
                AgentCallButton(target: target, app: appState).start()
            } label: {
                Image(systemName: "phone")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(target == nil ? Color.secondary.opacity(0.5) : Color.primary)
                    .frame(width: 36, height: 36)
                    .glassEffect(.regular.interactive(), in: .circle)
            }
            .buttonStyle(.plain)
            .disabled(target == nil)
            .help(target == nil ? "Send a message first to call" : "Call \(agent.displayName)")
            .accessibilityLabel("Call \(agent.displayName)")
            .accessibilityIdentifier("agent-menubar-call")
        }
    }

    // MARK: - Bottom Pill Composer

    private func composerPill(for agent: AgentProfile) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(attachments) { attachment in
                            attachmentChip(attachment)
                        }
                    }
                    .padding(.horizontal, 4)
                }
            }

            HStack(alignment: .center, spacing: 8) {
                Button(action: pickFiles) {
                    Image(systemName: "plus")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .disabled(attachments.count >= 10 || isSending)
                .help("Attach files or images")
                .accessibilityLabel("Attach files")

                TextField("Send a message", text: $draftText, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5))
                    .lineLimit(1...4)
                    .focused($inputFocused)
                    .onSubmit {
                        if canSend { sendMessage(to: agent) }
                    }
                    .accessibilityIdentifier("agent-menubar-input")

                DesktopVoiceButton(session: voice, draft: draftText)

                Button {
                    sendMessage(to: agent)
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(canSend ? .white : .secondary.opacity(0.75))
                        .frame(width: 28, height: 28)
                        .background(
                            Circle().fill(canSend ? ClaudeTheme.accent : Color.primary.opacity(0.12))
                        )
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .help("Send message")
                .accessibilityLabel("Send message")
                .accessibilityIdentifier("agent-menubar-send")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(isDragOver ? ClaudeTheme.accent : Color.primary.opacity(0.14), lineWidth: isDragOver ? 1.5 : 0.75)
            )
            .desktopVoiceInput(session: voice, text: $draftText, canSend: !isSending, onSend: {
                sendMessage(to: agent)
            }) {
                inputFocused = true
            }
            .onDrop(of: [.fileURL], isTargeted: $isDragOver) { providers in
                handleDrop(providers)
                return true
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 12)
    }

    private func attachmentChip(_ attachment: Attachment) -> some View {
        HStack(spacing: 5) {
            Image(systemName: attachment.type == .image ? "photo" : "doc")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(attachment.name)
                .font(.system(size: 11))
                .lineLimit(1)
                .frame(maxWidth: 110, alignment: .leading)
            Button {
                attachments.removeAll { $0.id == attachment.id }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .glassEffect(.regular, in: .capsule)
    }

    // MARK: - Empty State

    private var emptyAgentsView: some View {
        ContentUnavailableView {
            Label("No Local Agents", systemImage: "sparkles")
        } description: {
            Text("Create a local agent in the Agents tab to chat from the menu bar.")
        } actions: {
            Button("Open Agents") {
                controller.openSelectedAgentInMainWindow()
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(16)
    }

    // MARK: - Actions

    private func sendMessage(to agent: AgentProfile) {
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty, !isSending else { return }
        let outgoingText = trimmed
        let outgoingAttachments = attachments
        draftText = ""
        attachments = []
        isSending = true
        if !controller.isExpanded {
            controller.setExpanded(true)
        }
        Task {
            defer { isSending = false }
            do {
                _ = try await appState.sendMessageToAgent(
                    agent.id,
                    text: outgoingText,
                    attachments: outgoingAttachments
                )
                controller.syncViewedChatState()
            } catch {
                if draftText.isEmpty { draftText = outgoingText }
                if attachments.isEmpty { attachments = outgoingAttachments }
                errorMessage = error.localizedDescription
            }
        }
    }

    private func pickFiles() {
        let remaining = max(0, 10 - attachments.count)
        guard remaining > 0 else { return }
        controller.presentFilePicker { urls in
            let added = urls.prefix(remaining).compactMap(AttachmentFactory.fromFileURL)
            attachments.append(contentsOf: added)
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) {
        let remaining = max(0, 10 - attachments.count)
        guard remaining > 0 else { return }
        for provider in providers.prefix(remaining) {
            guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else { continue }
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL? = if let data = item as? Data {
                    URL(dataRepresentation: data, relativeTo: nil)
                } else if let direct = item as? URL {
                    direct
                } else {
                    nil
                }
                guard let url else { return }
                Task { @MainActor in
                    guard attachments.count < 10, let attachment = AttachmentFactory.fromFileURL(url) else { return }
                    attachments.append(attachment)
                }
            }
        }
    }
}

private struct AgentMenuBarPreview: View, Equatable {
    let messages: ArraySlice<ChatMessage>

    var body: some View {
        let previewText = latestPreviewText
        return ZStack(alignment: .leading) {
            if let previewText {
                Text(previewText)
                    .font(.system(size: 13))
                    .foregroundStyle(.primary.opacity(0.85))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(maxWidth: 260, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                    )
                    .padding(.horizontal, 14)
                    .padding(.top, 14)
                    .blur(radius: 4.5)
                    .opacity(0.8)
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .mask(
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: .black.opacity(0.6), location: 0.35),
                    .init(color: .black, location: 0.85),
                    .init(color: .clear, location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }

    private var latestPreviewText: String? {
        let visible = AgentConversationProjection.visibleMessages(Array(messages))
        for message in visible.reversed() {
            let trimmed = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return String(trimmed.prefix(240)) }
        }
        return nil
    }
}

private struct AgentMenuBarTranscript: View, Equatable {
    let agentName: String
    let messages: [ChatMessage]
    let isStreaming: Bool
    let isSending: Bool

    @State private var followingLatest = true

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.agentName == rhs.agentName && lhs.isStreaming == rhs.isStreaming
            && lhs.isSending == rhs.isSending && lhs.messages == rhs.messages
    }

    var body: some View {
        let transcriptItems = buildTranscriptItems()
        return Group {
            if transcriptItems.count <= 1 && !isStreaming {
                ContentUnavailableView {
                    Label("Say hi to \(agentName)", systemImage: "bubble.left.and.bubble.right")
                } description: {
                    Text("Messages stay synced with your agent conversation in Flowcy.")
                }
                .padding(.top, 70)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ChatTranscriptList(
                    items: transcriptItems,
                    isStreaming: isStreaming,
                    shouldScrollToBottom: isSending,
                    isAtBottom: $followingLatest,
                    rowPadding: EdgeInsets(top: 6, leading: 12, bottom: 16, trailing: 12),
                    accessibilityIdentifier: "agent-menubar-transcript"
                ) { accessory in
                    switch accessory.kind {
                    case .topPadding:
                        Color.clear.frame(height: 78)
                    case .streamingIndicator where accessory.id == ChatTranscriptListItem.agentTypingAccessoryID:
                        AgentTypingBubble()
                    default:
                        EmptyView()
                    }
                }
                .environment(\.isAgentConversation, true)
                .environment(\.showsTranscriptMessageSlider, false)
                .modifier(DesktopAgentPhotoRendering())
                .mask(
                    VStack(spacing: 0) {
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.0),
                                .init(color: .black.opacity(0.35), location: 0.45),
                                .init(color: .black, location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 82)
                        Rectangle().fill(.black)
                    }
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func buildTranscriptItems() -> [ChatTranscriptListItem] {
        var items: [ChatTranscriptListItem] = [
            .accessory(ChatTranscriptAccessory(id: "menubar-top-padding", kind: .topPadding)),
        ]
        items += ChatTranscriptListItem.items(for: messages, agentConversation: true)
        if ChatTranscriptListItem.agentShowsTyping(messages: messages, isStreaming: isStreaming) {
            items.append(.accessory(ChatTranscriptAccessory(
                id: ChatTranscriptListItem.agentTypingAccessoryID,
                kind: .streamingIndicator
            )))
        }
        return items
    }
}
