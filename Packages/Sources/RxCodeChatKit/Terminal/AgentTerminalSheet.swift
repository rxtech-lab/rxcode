import RuntimeProtocol
import SwiftUI

/// One sheet for a terminal. What the agent asked and the live terminal are
/// separate pages.
struct AgentTerminalSheet: View {
    enum Page: Hashable { case request, live }

    @Environment(\.dismiss) private var dismiss
    let model: AgentTerminals
    let presentation: AgentTerminals.Presentation
    @State private var path: [Page] = []
    @State private var sent = false
    @State private var request: RuntimeTerminalRequest?

    private var terminal: RuntimeTerminal? { model[presentation.id] }

    var body: some View {
        NavigationStack(path: $path) {
            page(presentation.asksFirst ? .request : .live)
                .navigationDestination(for: Page.self, destination: page)
        }
        .runtimeSize()
        .overlay {
            if sent {
                Label { Text("Sent to the agent", bundle: .module) } icon: { Image(systemName: "checkmark.circle.fill") }
                    .font(.headline)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 16)
                    .background(.regularMaterial, in: .rect(cornerRadius: 16))
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
            }
        }
        .animation(.default, value: sent)
        .sensoryFeedback(.success, trigger: sent) { $1 }
        .onChange(of: terminal?.request, initial: true) { previous, current in
            if let current {
                request = current
            } else if previous != nil, presentation.asksFirst || !path.isEmpty {
                finish()
            }
        }
        .onChange(of: terminal == nil) { _, isGone in if isGone { dismiss() } }
    }

    @ViewBuilder private func page(_ page: Page) -> some View {
        switch page {
        case .request:
            if let request = terminal?.request ?? request {
                AgentTerminalRequestPage(model: model, terminal: presentation.id, request: request) { path.append(.live) }
                    .id(request.id)
            }
        case .live:
            AgentTerminalLivePage(model: model, id: presentation.id, isRoot: !presentation.asksFirst) { path.append(.request) }
        }
    }

    /// Answered here, on another device or by the program itself.
    private func finish() {
        // Someone who watches the terminal keeps watching.
        guard path.last != .live else { return }
        sent = true
        Task {
            try? await Task.sleep(for: .seconds(0.9))
            sent = false
            // The agent can ask for the next value right away.
            if terminal?.request != nil { return }
            if presentation.asksFirst { dismiss() } else { path = [] }
        }
    }
}

/// What the agent needs, as native controls instead of the terminal's prompt.
struct AgentTerminalRequestPage: View {
    @Environment(\.dismiss) private var dismiss
    let model: AgentTerminals
    let terminal: UUID
    let request: RuntimeTerminalRequest
    let showTerminal: () -> Void
    @State private var text = ""
    @State private var isSending = false
    @State private var failure: String?
    @FocusState private var isFocused: Bool

    var body: some View {
        Group {
            if request.kind == .signIn {
                AgentTerminalSignInPage(model: model, terminal: terminal, request: request) { send(.done) }
            } else {
                form
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(Text(verbatim: model[terminal]?.title ?? ""))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button { dismiss() } label: { Text("Not Now", bundle: .module) }
            }
            if request.kind == .input {
                ToolbarItem(placement: .confirmationAction) {
                    Button { send(.text(text)) } label: { Text("Send", bundle: .module) }
                        .disabled(isSending)
                }
            }
            #if os(iOS)
            ToolbarItem(placement: .bottomBar) { terminalButton }
            ToolbarItem(placement: .bottomBar) { Spacer() }
            ToolbarItem(placement: .bottomBar) { declineButton }
            #else
            ToolbarItemGroup(placement: .automatic) {
                terminalButton
                declineButton
            }
            #endif
        }
        .overlay { if isSending { ProgressView().controlSize(.large) } }
        .alert(Text("Could not send your answer", bundle: .module),
               isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button(role: .cancel) {} label: { Text("OK", bundle: .module) }
        } message: { Text(verbatim: failure ?? "") }
        .onAppear { isFocused = true }
    }

    private var terminalButton: some View {
        Button(action: showTerminal) {
            Label { Text("Show Terminal", bundle: .module) } icon: { Image(systemName: "terminal") }
        }
    }

    private var declineButton: some View {
        Button(role: .destructive) { send(.declined) } label: { Text("Decline", bundle: .module) }
            .disabled(isSending)
    }

    private var form: some View {
        Form {
            Section {
                MarkdownContentView(text: request.message)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if request.kind == .choice {
                Section {
                    ForEach(Array(request.options.enumerated()), id: \.offset) { index, option in
                        Button { send(.option(index)) } label: {
                            HStack {
                                Text(verbatim: option).multilineTextAlignment(.leading)
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tertiary).accessibilityHidden(true)
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .disabled(isSending)
                    }
                }
            } else {
                Section {
                    field
                        .labelsHidden()
                        .focused($isFocused)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .submitLabel(.send)
                        .onSubmit { send(.text(text)) }
                } header: {
                    Text(verbatim: label)
                } footer: {
                    Text(request.secret
                        ? "Typed straight into the terminal. The agent can’t see it, and it isn’t saved in the chat."
                        : "Typed into the terminal for you.", bundle: .module)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var label: String {
        request.label ?? (request.secret ? String(localized: "Password", bundle: .module) : String(localized: "Value", bundle: .module))
    }

    @ViewBuilder private var field: some View {
        if request.secret {
            SecureField(text: $text, prompt: Text(verbatim: label)) { Text(verbatim: label) }
                .privacySensitive()
        } else {
            TextField(text: $text, prompt: Text(verbatim: label)) { Text(verbatim: label) }
        }
    }

    private func send(_ answer: RuntimeTerminalAnswer) {
        guard !isSending else { return }
        isSending = true
        Task {
            do {
                try await model.answer(request, in: terminal, answer)
                text = ""
            } catch { failure = error.localizedDescription }
            isSending = false
        }
    }
}
