import OSLog
import SwiftUI
import UIKit
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import TipKit

/// Modal sheet for composing a new thread. Captures the prompt + config knobs
/// (branch, model, thinking level, permission mode), fires `requestNewSession` on submit, then
/// watches the session list for the freshly-created summary and dismisses,
/// handing the new session ID back to the caller so it can navigate.
private let newThreadLogger = Logger(subsystem: "com.idealapp.RxCodeMobile", category: "NewThread")

private let newThreadAccent = LinearGradient(
    colors: [
        Color(red: 0.95, green: 0.6, blue: 0.4),
        Color(red: 0.85, green: 0.5, blue: 0.55),
        Color(red: 0.65, green: 0.5, blue: 0.7),
    ],
    startPoint: .topLeading,
    endPoint: .bottomTrailing
)

struct NewThreadSheet: View {
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.dismiss) private var dismiss

    let projectID: UUID
    var preferredBranch: String? = nil
    let onSessionCreated: (String) -> Void

    @State private var attachments = MobileAgentAttachmentDraft()
    @State private var uploadProgress: (sent: Int64, total: Int64)?
    @State private var isSubmitting = false
    @State private var focusDismissalGeneration = 0
    @State private var awaitingFromSessionIDs: Set<String>?
    /// Re-requests a snapshot, then gives up, when the Mac never reports the
    /// new thread — so the send button can't spin forever.
    @State private var submitWatchdog: Task<Void, Never>?
    @State private var submitError: String?
    @State private var runtimeRequest: (id: UUID, prompt: String, model: String?)?

    // Restore model choices on this device and seed the remaining settings from the Mac.
    @State private var draft: String
    @State private var createdDebateID: String?
    @State private var planModeEnabled = false
    @State private var selectedProvider: AgentProvider?
    @State private var selectedModelID: String?
    @State private var selectedEffort: String?
    @State private var selectedPermissionMode: PermissionMode = .auto
    @State private var didSeedPermissionMode = false
    @State private var hasPickedModelSettings = false

    init(projectID: UUID, preferredBranch: String? = nil, initialText: String? = nil,
         onSessionCreated: @escaping (String) -> Void) {
        self.projectID = projectID
        self.preferredBranch = preferredBranch
        self.onSessionCreated = onSessionCreated
        _draft = State(initialValue: initialText ?? "")
    }

    private var projectName: String {
        state.projects.first(where: { $0.id == projectID })?.name ?? String(localized: "this project")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 28) {
                    header
                    NewThreadComposer(
                        text: $draft, attachments: attachments, allowsPhotos: state.runtimeSession == nil, isSubmitting: isSubmitting,
                        focusDismissalGeneration: focusDismissalGeneration, onSubmit: submit
                    )
                    NewThreadConfigStrip(
                        projectID: projectID,
                        preferredBranch: preferredBranch,
                        selectedProvider: $selectedProvider,
                        selectedModelID: $selectedModelID,
                        selectedEffort: $selectedEffort,
                        selectedPermissionMode: $selectedPermissionMode,
                        planModeEnabled: $planModeEnabled,
                        allowsPlanMode: !attachments.hasAttachments,
                        onPickModelSettings: { hasPickedModelSettings = true },
                        onPresentSettings: { focusDismissalGeneration += 1 }
                    )
                    .environmentObject(state)
                    .disabled(isSubmitting)
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 32)
            }
            .mobileDismissesKeyboardOnScroll(.interactively)
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .overlay {
                if state.runtimeSession != nil, isSubmitting {
                    ProgressView("Starting thread…").padding().glassEffect()
                } else if let uploadProgress {
                    VStack(spacing: 8) {
                        let fraction = Double(uploadProgress.sent) / Double(max(uploadProgress.total, 1))
                        Text(uploadProgress.sent < uploadProgress.total ? "Uploading photos" : "Starting thread…")
                            .font(.headline)
                        ProgressView(value: fraction)
                        Text("\(fraction.formatted(.percent)) · \(uploadProgress.sent.formatted(.byteCount(style: .file))) / \(uploadProgress.total.formatted(.byteCount(style: .file)))")
                            .font(.caption.monospacedDigit())
                    }
                    .padding()
                    .frame(maxWidth: 260)
                    .background(.regularMaterial, in: .rect(cornerRadius: 16))
                    .accessibilityElement(children: .combine)
                }
            }
            .navigationTitle("New Thread")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSubmitting)
                }
            }
        }
        .interactiveDismissDisabled(isSubmitting)
        .mobileSheetPresentation()
        .sheet(isPresented: $planModeEnabled, onDismiss: {
            guard let id = createdDebateID else { return }
            onSessionCreated(id)
            dismiss()
        }) {
            MobileDebateSetup(projectID: projectID, goal: $draft,
                             agent: .init(provider: selectedProvider, model: selectedModelID),
                             action: .create { createdDebateID = $0 })
                .mobileSheetPresentation([.large])
        }
        .task { await state.runtimeSession?.loadModels() }
        .onChange(of: state.runtimeSession?.modelSections.first?.models.first?.id, initial: true) { _, first in
            guard state.runtimeSession != nil, !hasPickedModelSettings else { return }
            selectedProvider = .remote
            selectedModelID = first
        }
        .onChange(of: state.desktopSettings, initial: true) { _, settings in
            seedConfigIfNeeded(settings)
        }
        .background {
            // Subscribe only after sending. The current value also covers a
            // session that arrived before SwiftUI mounted this subscription.
            if awaitingFromSessionIDs != nil {
                Color.clear.onReceive(state.sessionUpdates, perform: attemptJumpToNewSession)
            }
        }
        .onDisappear {
            submitWatchdog?.cancel()
            submitWatchdog = nil
        }
        .alert(
            "Couldn't Start Thread",
            isPresented: Binding(
                get: { submitError != nil },
                set: { if !$0 { submitError = nil } }
            )
        ) {
            Button("OK", role: .cancel) { submitError = nil }
        } message: {
            Text(submitError ?? "")
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(newThreadAccent)
                .padding(.bottom, 2)

            Text("What should we build in \(projectName)?")
                .font(.system(size: 22, weight: .semibold))
                .multilineTextAlignment(.center)
                .foregroundStyle(.primary)

            Text("Describe a task, paste a snippet, or ask a question.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 8)
        .padding(.top, 8)
    }

    // MARK: - Actions

    private func seedConfigIfNeeded(_ settings: MobileSettingsSnapshot?) {
        guard state.runtimeSession == nil, let settings else { return }
        if !didSeedPermissionMode {
            didSeedPermissionMode = true
            selectedPermissionMode = settings.permissionMode
        }
        guard !hasPickedModelSettings else { return }
        if let saved = MobileModelPreferences.selection(in: settings) {
            selectedProvider = saved.provider
            selectedModelID = saved.model
            selectedEffort = saved.effort
        } else {
            selectedProvider = settings.selectedAgentProvider
            selectedModelID = settings.selectedModel
            selectedEffort = nil
        }
    }

    private func submit(_ body: String) {
        let files = attachments.files
        guard !isSubmitting, !attachments.isPreparing, !body.isEmpty || !files.isEmpty else { return }
        isSubmitting = true
        MobileHaptics.buttonTap()
        if let runtime = state.runtimeSession {
            let id = runtimeRequest.flatMap { $0.prompt == body && $0.model == selectedModelID ? $0.id : nil } ?? UUID()
            runtimeRequest = (id, body, selectedModelID)
            Task {
                do {
                    let runID = try await runtime.startThread(
                        id: id, workspaceID: projectID, modelID: selectedModelID, prompt: body
                    )
                    openSession(runID.uuidString)
                } catch { failSubmit(error.localizedDescription) }
            }
            return
        }
        newThreadLogger.info("[NewThread] submit project=\(projectID.uuidString, privacy: .public) attachments=\(files.count, privacy: .public) pendingBranchOps=\(state.inFlightBranchOps.count, privacy: .public) connection=\(String(describing: state.connectionState), privacy: .public)")
        Task {
            // Make sure the desktop has parked the picked branch's worktree
            // before the new session spawns; otherwise the two payloads race
            // and the thread lands on the project root instead of the
            // selected branch's worktree.
            await state.waitForPendingBranchOps()
            let levels = state.desktopSettings?.reasoningLevels(for: selectedProvider, model: selectedModelID) ?? []
            let effort = levels.first { $0.id == selectedEffort }?.id
            if files.isEmpty {
                awaitingFromSessionIDs = Set(state.sessions.lazy.filter { $0.projectId == projectID }.map(\.id))
            }
            do {
                let sessionID = try await state.requestNewSession(
                    projectID: projectID,
                    initialText: body,
                    agentProvider: selectedProvider,
                    model: selectedModelID,
                    effort: effort,
                    permissionMode: selectedPermissionMode,
                    planMode: false,
                    attachmentFiles: files
                ) { sent, total in
                    uploadProgress = (sent, total)
                }
                if let sessionID {
                    openSession(sessionID)
                } else if awaitingFromSessionIDs != nil {
                    startSubmitWatchdog()
                }
            } catch {
                failSubmit(error.localizedDescription)
            }
        }
    }

    private func startSubmitWatchdog() {
        submitWatchdog?.cancel()
        submitWatchdog = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(8))
            } catch {
                return
            }
            guard awaitingFromSessionIDs != nil else { return }
            newThreadLogger.warning("[NewThread] no new thread after 8s; requesting snapshot connection=\(String(describing: state.connectionState), privacy: .public)")
            await state.requestSnapshot(reason: "new_thread_watchdog")
            do {
                try await Task.sleep(for: .seconds(22))
            } catch {
                return
            }
            guard awaitingFromSessionIDs != nil else { return }
            newThreadLogger.error("[NewThread] gave up waiting for the new thread after 30s connection=\(String(describing: state.connectionState), privacy: .public)")
            failSubmit(String(localized: "Your Mac didn't confirm the new thread. It may still appear in the thread list in a moment."))
        }
    }

    private func failSubmit(_ message: String) {
        submitWatchdog?.cancel()
        submitWatchdog = nil
        awaitingFromSessionIDs = nil
        isSubmitting = false
        uploadProgress = nil
        UINotificationFeedbackGenerator().notificationOccurred(.error)
        submitError = message
    }

    private func attemptJumpToNewSession(in sessions: [SessionSummary]) {
        guard let existing = awaitingFromSessionIDs else { return }
        let newest = sessions.lazy
            .filter { $0.projectId == projectID && !existing.contains($0.id) && !state.isOlderThread($0) }
            .max(by: { $0.updatedAt < $1.updatedAt })
        guard let newest else { return }
        openSession(newest.id)
    }

    private func openSession(_ sessionID: String) {
        newThreadLogger.info("[NewThread] thread created session=\(sessionID, privacy: .public) project=\(projectID.uuidString, privacy: .public)")
        submitWatchdog?.cancel()
        submitWatchdog = nil
        awaitingFromSessionIDs = nil
        AnalyticsService.shared.log(.threadCreated, parameters: [
            "project_id": projectID.uuidString,
            "session_id": sessionID,
        ])
        MobileHaptics.connected()
        onSessionCreated(sessionID)
        dismiss()
    }
}

private struct NewThreadComposer: View {
    @Binding var text: String
    let attachments: MobileAgentAttachmentDraft
    let allowsPhotos: Bool
    let isSubmitting: Bool
    let focusDismissalGeneration: Int
    let onSubmit: (String) -> Void
    @State private var voiceSession = MobileVoiceInputSession()
    @State private var pickingPhotos = false
    @FocusState private var isFocused: Bool

    var body: some View {
        composer
        .modifier(MobileDraftPhotoPicker(isPresented: $pickingPhotos, draft: attachments))
        .mobileAttachmentFeedback(attachments)
        .mobileVoiceInput(session: voiceSession, text: $text)
        .animation(.spring(duration: 0.35, bounce: 0.15), value: voiceSession.mode)
        .onChange(of: voiceSession.mode) { _, mode in
            if mode != .idle { isFocused = false }
        }
        .onChange(of: focusDismissalGeneration) { _, _ in isFocused = false }
        .task {
            // Request keyboard focus after the field mounts, without a fixed delay.
            await Task.yield()
            guard !Task.isCancelled, focusDismissalGeneration == 0,
                  !pickingPhotos, !voiceSession.isPresented, !isSubmitting else { return }
            isFocused = true
        }
        .onChange(of: isFocused) { _, focused in
            if focused { newThreadLogger.debug("PERFORMANCE: mobile new-thread composer ready") }
        }
    }

    // MARK: - Composer

    private var composer: some View {
        ZStack(alignment: .topLeading) {
            VStack(alignment: .trailing, spacing: 8) {
                MobileAttachmentComposerContent(draft: attachments) {
                    TextField(
                        attachments.hasAttachments ? String(localized: "Add a caption or send") : String(localized: "Describe what to build…"),
                        text: $text,
                        axis: .vertical
                    )
                    .lineLimit(4 ... 14)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .focused($isFocused)
                    .disabled(isSubmitting)
                    .submitLabel(.return)
                    .accessibilityIdentifier("new-thread-input")
                }
                .disabled(isSubmitting)

                HStack(spacing: 8) {
                    if allowsPhotos {
                        MobileComposerButton("Attach Photos", systemImage: "plus") {
                            MobileHaptics.buttonTap()
                            isFocused = false
                            pickingPhotos = true
                        }
                        .disabled(isSubmitting || attachments.isPreparing)
                        .accessibilityIdentifier("new-thread-attach-photos")
                    }
                    MobileVoiceMicButton(text: $text, session: voiceSession)
                        .disabled(isSubmitting)
                        .accessibilityIdentifier("new-thread-voice-input")
                    Spacer()
                    NewThreadSendButton(text: $text, attachments: attachments, isSubmitting: isSubmitting) { body in
                        isFocused = false
                        onSubmit(body)
                    }
                }
            }
            .opacity(voiceSession.isPresented ? 0 : 1)
            .allowsHitTesting(!voiceSession.isPresented)
            .accessibilityHidden(voiceSession.isPresented)
            if voiceSession.isPresented {
                VStack(alignment: .leading, spacing: 8) {
                    MobileVoiceCancelButton { text = voiceSession.discard() }
                    switch voiceSession.mode {
                    case .recording:
                        MobileVoiceRecordingContent(session: voiceSession)
                    case .review:
                        MobileVoiceReviewContent(session: voiceSession, canSend: !isSubmitting && !attachments.isPreparing) {
                            text = voiceSession.draft
                            voiceSession.endReview()
                            isFocused = false
                            onSubmit(text.trimmingCharacters(in: .whitespacesAndNewlines))
                        } onEdit: {
                            text = voiceSession.draft
                            voiceSession.endReview()
                            isFocused = true
                        }
                    case .idle:
                        EmptyView()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .transition(.blurReplace)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 10)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
                .shadow(color: .black.opacity(0.04), radius: 12, x: 0, y: 4)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.secondary.opacity(0.18), lineWidth: 0.5)
        )
    }
}

/// Only the field and send affordance need to read the draft while typing.
private struct NewThreadSendButton: View {
    @Binding var text: String
    let attachments: MobileAgentAttachmentDraft
    let isSubmitting: Bool
    let onSubmit: (String) -> Void

    private static let contentCharacters = CharacterSet.whitespacesAndNewlines.inverted

    var body: some View {
        let canSend = !isSubmitting && !attachments.isPreparing
            && (!attachments.files.isEmpty || text.unicodeScalars.contains(where: Self.contentCharacters.contains))
        Button {
            onSubmit(text.trimmingCharacters(in: .whitespacesAndNewlines))
        } label: {
            ZStack {
                Circle()
                    .fill(canSend ? AnyShapeStyle(newThreadAccent) : AnyShapeStyle(Color.secondary.opacity(0.18)))
                    .frame(width: 36, height: 36)

                if isSubmitting {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                } else {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(canSend ? Color.white : .secondary)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(!canSend)
        .accessibilityLabel("Send")
        .accessibilityIdentifier("new-thread-send")
        .animation(.easeInOut(duration: 0.15), value: canSend)
        .animation(.easeInOut(duration: 0.15), value: isSubmitting)
    }

}

// MARK: - Create Branch Sheet

struct CreateBranchSheet: View {
    /// How a new branch gets materialized on the desktop. Mirrors the desktop's
    /// `CreateBranchSheet.BranchMode`.
    enum BranchMode: String, CaseIterable, Identifiable {
        /// `git worktree add -b` — isolated checkout in a sibling directory.
        case worktree
        /// `git checkout -b` in the project root — mutates the main repo.
        case checkout

        var id: String { rawValue }

        var label: LocalizedStringResource {
            switch self {
            case .worktree: "New worktree"
            case .checkout: "Branch + checkout"
            }
        }

        var hint: LocalizedStringResource {
            switch self {
            case .worktree:
                "Creates an isolated worktree so this thread works without touching the main checkout."
            case .checkout:
                "Creates the branch and checks it out in the project root, changing the main checkout."
            }
        }
    }

    @EnvironmentObject private var state: MobileAppState
    @Environment(\.dismiss) private var dismiss
    let projectID: UUID
    let baseBranch: String?

    @State private var branchText: String = "rxcode/"
    @State private var mode: BranchMode = .worktree
    @State private var isSubmitting = false
    @FocusState private var isFocused: Bool

    private var trimmed: String {
        branchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var validationError: LocalizedStringResource? {
        if trimmed.isEmpty { return "Branch name is required." }
        if trimmed.hasSuffix("/") { return "Branch name cannot end with “/”." }
        if trimmed == "rxcode/" { return "Add a branch name after the prefix." }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("rxcode/feature-name", text: $branchText)
                        .font(.system(.body, design: .monospaced))
                        .autocorrectionDisabled(true)
                        .textInputAutocapitalization(.never)
                        .focused($isFocused)
                        .disabled(isSubmitting)
                        .submitLabel(.go)
                        .onSubmit(submit)
                } header: {
                    Text("Branch name")
                } footer: {
                    if let base = baseBranch {
                        Text("Created from \(base)")
                    } else {
                        Text("Created from the project's current branch")
                    }
                }

                if let error = validationError, !trimmed.isEmpty, trimmed != "rxcode/" {
                    Section { Text(error).foregroundStyle(.secondary) }
                }

                Section {
                    Picker("Mode", selection: $mode) {
                        ForEach(BranchMode.allCases) { m in
                            Text(m.label).tag(m)
                        }
                    }
                    .pickerStyle(.menu)
                    .disabled(isSubmitting)
                } header: {
                    Text("Mode")
                } footer: {
                    Text(mode.hint)
                }
            }
            .navigationTitle("Create branch")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSubmitting)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        submit()
                    } label: {
                        if isSubmitting {
                            ProgressView()
                        } else {
                            Text("Create")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(validationError != nil || isSubmitting)
                }
            }
            .onAppear {
                DispatchQueue.main.async { isFocused = true }
            }
        }
        .mobileSheetPresentation([.medium])
    }

    private func submit() {
        guard validationError == nil else { return }
        isSubmitting = true
        let name = trimmed
        let useWorktree = mode == .worktree
        Task {
            await state.createProjectBranch(projectID: projectID, branch: name, useWorktree: useWorktree)
            isSubmitting = false
            dismiss()
        }
    }
}
