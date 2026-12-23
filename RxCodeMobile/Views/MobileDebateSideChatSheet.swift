import RxCodeCore
import RxCodeSync
import SwiftUI

/// Keeps plan questions and follow-ups in a separate thread, leaving the
/// debate, selected plan version and unsent debate comments in place.
struct MobileDebateSideChatSheet: View {
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.dismiss) private var dismiss
    let sessionID: String
    let page: MobileDebatePlanView.Page

    private let draftKey: String
    @State private var draft: String
    @State private var chatID: String?
    @State private var sending = false
    @State private var error: String?

    init(sessionID: String, page: MobileDebatePlanView.Page) {
        self.sessionID = sessionID
        self.page = page
        draftKey = "debate.sideChatDraft.\(sessionID.lowercased())"
        _draft = State(initialValue: UserDefaults.standard.string(forKey: draftKey) ?? "")
    }

    var body: some View {
        NavigationStack {
            MobileDebatePlanView(sessionID: sessionID, page: page, canComment: false) { _, _, _ in }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .safeAreaInset(edge: .bottom, spacing: 0) { composer }
                .navigationTitle("Side Chat")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { closeButton }
                    if let chats = state.sessionListIndex.planSideChats[sessionID], !chats.isEmpty {
                        ToolbarItem(placement: .topBarTrailing) {
                            MobileActionMenu {
                                ForEach(chats) { chat in
                                    Button(chat.title) {
                                        MobileHaptics.buttonTap()
                                        chatID = chat.id
                                    }
                                }
                            } label: {
                                Label("Previous Side Chats", systemImage: "clock")
                            }
                            .stableMenu(for: sessionID, chats.map(\.id), chats.map(\.title))
                            .accessibilityIdentifier("debate-side-chat-history")
                        }
                    }
                }
                .navigationDestination(item: $chatID) { id in
                    MobileChatView(sessionID: id, showsThreadToolbar: false)
                        .navigationTitle("Side Chat")
                        .toolbar { ToolbarItem(placement: .confirmationAction) { closeButton } }
                }
                .disabled(sending)
                .overlay {
                    if sending {
                        ProgressView("Starting side chat…")
                            .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    }
                }
                .alert("Could Not Start Side Chat", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                    Button("OK", role: .cancel) {}
                } message: { Text(error ?? "") }
        }
        .interactiveDismissDisabled(sending)
        // Keep live edits in the composer. Delayed defaults updates must never replace newer keystrokes.
        .onChange(of: draft) { _, value in
            UserDefaults.standard.set(value, forKey: draftKey)
        }
    }

    private var closeButton: some View {
        Button("Done") {
            MobileHaptics.buttonTap()
            dismiss()
        }
        .disabled(sending)
        .accessibilityIdentifier("debate-side-chat-done")
    }

    private var composer: some View {
        VStack(spacing: 0) {
            Text("Your questions and replies stay out of the debate.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal)
                .padding(.top, 8)
            MobileInputBar(
                text: $draft, isStreaming: false, onSend: start, onStop: {},
                prompt: String(localized: "Ask about this plan…"), clearsTextOnSend: false,
                sendEnabled: state.isDesktopTaskSyncReady && !sending,
                fieldIdentifier: "debate-side-chat-input", sendIdentifier: "debate-side-chat-send"
            )
        }
        .background(.bar)
    }

    private func start(_ text: String) {
        guard !sending, state.isDesktopTaskSyncReady else { return }
        sending = true
        let request = DebateRequest.sideChat(sessionID: sessionID, versionID: page.versionID, text: text)
        Task {
            defer { sending = false }
            do {
                let chat = try await state.autopilotSend(.debates, .debate, body: request, as: SessionSummary.self)
                state.upsertSessionSummary(chat)
                draft = ""
                chatID = chat.id
                MobileHaptics.connected()
            } catch {
                MobileHaptics.connectionError()
                self.error = error.localizedDescription
            }
        }
    }
}
