import RuntimeProtocol
import SwiftUI

/// Signs the runtime in to the Git host that refused a clone, then clones again.
struct GitSignIn: View {
    let access: RuntimeGitAccess
    let machineName: String
    let busy: Bool
    /// Nil for SSH, where the key on the runtime is the sign-in.
    let clone: (RuntimeGitCredential?) -> Void
    @State private var username = ""
    @State private var token = ""
    @State private var copies = 0

    private var credential: RuntimeGitCredential {
        .init(username: username.trimmingCharacters(in: .whitespacesAndNewlines),
              password: token.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    private var ready: Bool {
        access.usesSSH || (!credential.username.isEmpty && !credential.password.isEmpty)
    }

    var body: some View {
        Form {
            if access.usesSSH { key } else { account }
        }
        .formStyle(.grouped)
        .navigationTitle("Sign In to \(access.host)")
        #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(access.usesSSH ? "Try Again" : "Clone", action: submit).disabled(busy || !ready)
            }
        }
        .sensoryFeedback(.success, trigger: copies)
    }

    @ViewBuilder private var account: some View {
        Section {
            TextField("Username", text: $username)
                .textContentType(.username)
                .autocorrectionDisabled()
                #if os(iOS)
                    .textInputAutocapitalization(.never)
                #endif
            SecureField("Access token", text: $token)
                .onSubmit(submit)
            if let page = Self.tokenPage(for: access.host) {
                Link("Create a Token…", destination: page)
            }
        } footer: {
            if access.host == "github.com" {
                Text("To push and open pull requests, grant write access to Contents and Pull requests. Update the runtime to choose the Flowcy GitHub App.")
            } else {
                Text("Use a token that can read this repository. To let agents push, it also needs write access. Most hosts don’t accept your account password here.")
            }
        }
        Section {
            Text("The token is sent encrypted and saved on \(machineName) in a file only its Linux user can read. Agents on that runtime can use it.")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var key: some View {
        if let publicKey = access.publicKey {
            Section {
                Text(verbatim: publicKey).font(.callout.monospaced()).textSelection(.enabled)
                Button(copies == 0 ? "Copy Key" : "Copied", systemImage: copies == 0 ? "doc.on.doc" : "checkmark") {
                    #if os(macOS)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(publicKey, forType: .string)
                    #else
                        UIPasteboard.general.string = publicKey
                    #endif
                    copies += 1
                }
                if let page = Self.keyPage(for: access.host) {
                    Link("Add the Key to Your Account…", destination: page)
                }
            } header: {
                Text("Public key of \(machineName)")
            } footer: {
                Text("Add this key to your account on \(access.host), then try again. The private key stays on \(machineName), and agents there can use it.")
            }
        } else {
            Section {
                Text("Set up an SSH key for \(access.host) on \(machineName), then try again.")
            }
        }
    }

    private func submit() {
        guard ready, !busy else { return }
        clone(access.usesSSH ? nil : credential)
    }

    static func tokenPage(for host: String) -> URL? {
        switch host {
        case "github.com": URL(string: "https://github.com/settings/personal-access-tokens/new")
        case "gitlab.com": URL(string: "https://gitlab.com/-/user_settings/personal_access_tokens")
        default: nil
        }
    }

    static func keyPage(for host: String) -> URL? {
        switch host {
        case "github.com": URL(string: "https://github.com/settings/ssh/new")
        case "gitlab.com": URL(string: "https://gitlab.com/-/user_settings/ssh_keys")
        default: nil
        }
    }
}

#Preview("Token") {
    NavigationStack {
        GitSignIn(access: .init(host: "github.com", usesSSH: false), machineName: "Build Server", busy: false) { _ in }
    }
    .runtimeSize()
}

#Preview("SSH key") {
    NavigationStack {
        GitSignIn(
            access: .init(
                host: "github.com",
                publicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExampleExampleExampleExampleExampleExample rxcode@build",
                usesSSH: true),
            machineName: "Build Server", busy: false) { _ in }
    }
    .runtimeSize()
}
