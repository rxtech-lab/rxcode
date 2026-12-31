import RuntimeProtocol
import RxCodeCore
import SwiftUI

struct RuntimeProjectCloseButton: View {
    let close: () -> Void

    var body: some View {
        Button(action: close) {
            Image(systemName: "xmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ClaudeTheme.textPrimary)
                .frame(width: 28, height: 28)
                .background(ClaudeTheme.surfaceSecondary, in: Circle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
        .accessibilityLabel("Close")
        .help("Close")
        .accessibilityIdentifier("runtime-project-close")
    }
}

struct RuntimeProjectHeader<Actions: View>: View {
    let workspace: RuntimeWorkspace
    let machine: String
    let offline: Bool
    let close: (() -> Void)?
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "folder.fill")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(ClaudeTheme.accent)
                .frame(width: 36, height: 36)
                .background(ClaudeTheme.accentSubtle, in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: (workspace.path as NSString).lastPathComponent)
                    .font(.system(size: ClaudeTheme.size(15), weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 8) {
                    Label(machine, systemImage: "server.rack")
                    if offline {
                        Label("Reconnecting", systemImage: "network.slash")
                            .foregroundStyle(ClaudeTheme.statusWarning)
                    } else if let branch = workspace.branch, !branch.isEmpty {
                        Text(verbatim: "·")
                        Label(branch, systemImage: "arrow.triangle.branch")
                    }
                }
                .font(.system(size: ClaudeTheme.size(12)))
                .foregroundStyle(ClaudeTheme.textSecondary)
            }
            .lineLimit(1)
            .truncationMode(.middle)
            .help(workspace.path)
            .contextMenu {
                Button("Copy Project Path", systemImage: "doc.on.doc") { copyToPasteboard(workspace.path) }
            }
            Spacer(minLength: 0)
            HStack(spacing: 8) { actions() }
                .buttonStyle(ClaudeSecondaryButtonStyle())
                .labelStyle(.titleAndIcon)
                .fixedSize()
            if let close { RuntimeProjectCloseButton(close: close) }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 13)
    }
}

struct RuntimeProjectApproval: View {
    let approval: RuntimeApproval
    let decide: ((Bool) -> Void)?
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "hand.raised.fill")
                    .foregroundStyle(ClaudeTheme.statusWarning)
                    .accessibilityHidden(true)
                Text("Approval required")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    copyToClipboard(approval.detail, feedback: $copied)
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.callout)
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }
                .buttonStyle(.plain)
                .help("Copy request")
            }
            ScrollView {
                Text(verbatim: approval.detail)
                    .font(.system(size: ClaudeTheme.size(12), design: .monospaced))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 144)
            .fixedSize(horizontal: false, vertical: true)
            .background(ClaudeTheme.codeBackground, in: RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall))
            if let decide {
                HStack(spacing: 10) {
                    Spacer()
                    Button("Deny", role: .destructive) { decide(false) }
                        .buttonStyle(ClaudeSecondaryButtonStyle())
                    Button("Allow Once") { decide(true) }
                        .buttonStyle(ClaudeAccentButtonStyle())
                }
            } else {
                Text("A device with approval access must respond.")
                    .font(.callout)
                    .foregroundStyle(ClaudeTheme.textSecondary)
            }
        }
        .padding(14)
        .background(ClaudeTheme.surfacePrimary, in: RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusLarge))
        .overlay {
            RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusLarge)
                .strokeBorder(ClaudeTheme.statusWarning.opacity(0.4))
        }
    }
}

struct RuntimeProjectComposer: View {
    let recipient: String
    @Binding var draft: String
    let retry: Bool
    let canSubmit: Bool
    let interrupt: (() -> Void)?
    let send: () -> Void
    @FocusState private var focused: Bool

    private var canSend: Bool {
        canSubmit && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField("Message \(recipient)", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: ClaudeTheme.size(14)))
                .lineLimit(1...6)
                .padding(.vertical, 6)
                .focused($focused)
                .disabled(retry)
            if let interrupt {
                ClaudeStopButton(action: interrupt)
                    .accessibilityLabel("Interrupt")
                    .help("Interrupt")
            } else if retry {
                Button("Retry", systemImage: "arrow.clockwise", action: send)
                    .buttonStyle(ClaudeSecondaryButtonStyle())
                    .disabled(!canSend)
            } else {
                ClaudeSendButton(isEnabled: canSend, action: send)
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("Send")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 9)
        .padding(.vertical, 8)
        .background(ClaudeTheme.inputBackground, in: RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusLarge))
        .overlay {
            RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusLarge)
                .strokeBorder(focused ? ClaudeTheme.accent.opacity(0.65) : ClaudeTheme.inputBorder)
        }
    }
}
