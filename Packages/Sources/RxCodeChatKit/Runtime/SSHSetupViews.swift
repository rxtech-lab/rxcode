#if os(macOS)
    import Foundation
    import RuntimeProtocol
    import SwiftUI

    extension RuntimeSSHSetup {
        struct ServerInfo {
            var architecture = ""
            /// Nil when no managed runtime is installed.
            var version: String?
            var lingers = true
            var missing: [ServerTool] = []

            var outdated: Bool {
                guard let version, !LocalRuntimeArchive.isLocalVersion(version) else { return true }
                func parts(_ value: String) -> [Int] { value.split(separator: ".").compactMap { Int($0) } }
                return parts(version).lexicographicallyPrecedes(parts(RuntimeDistribution.preview))
            }
        }
    }

    struct SSHSetupHeaderView: View {
        let choosingMethod: Bool
        let host: String
        let user: String

        var body: some View {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    ForEach(0..<2) { index in
                        Capsule().fill(
                            index == 0 || choosingMethod ? Color.accentColor : Color.secondary.opacity(0.2)
                        )
                        .frame(width: 34, height: 4)
                    }
                    Text(choosingMethod ? "Step 2 of 2" : "Step 1 of 2").font(.subheadline).foregroundStyle(
                        .secondary)
                }
                Text(choosingMethod ? "How do you sign in?" : "Where’s your Linux server?")
                    .font(.largeTitle.bold())
                if choosingMethod {
                    Label(user.isEmpty ? host : "\(user)@\(host)", systemImage: "server.rack")
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                } else {
                    Text("Use the address and username from your server provider.")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    struct SSHRepairChoicesView: View {
        let address: String
        let server: RuntimeSSHSetup.ServerInfo
        let hasTools: Bool
        let onUpdate: () -> Void
        let onKeepRunning: () -> Void
        let onInstallTools: () -> Void
        let onFixWithAgent: () -> Void

        var body: some View {
            VStack(alignment: .leading, spacing: 16) {
                Text("How do you want to fix it?").font(.largeTitle.bold())
                Label(address, systemImage: "server.rack")
                    .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    .padding(.bottom, 8)
                if server.outdated {
                    Button(action: onUpdate) {
                        if let version = server.version {
                            RuntimeChoice(
                                title: "Update Runtime",
                                subtitle: "Replace \(version) with the signed version \(RuntimeDistribution.preview).",
                                symbol: "arrow.down.circle")
                        } else {
                            RuntimeChoice(
                                title: "Install Runtime",
                                subtitle: "Install the signed version \(RuntimeDistribution.preview).",
                                symbol: "arrow.down.circle")
                        }
                    }
                }
                if !server.lingers, server.version != nil {
                    Button(action: onKeepRunning) {
                        RuntimeChoice(
                            title: "Keep Running After Logout",
                            subtitle: "Linux stops the runtime when you sign out. Turn on lingering to keep it running and start it at boot.",
                            symbol: "power")
                    }
                }
                if hasTools, !server.missing.isEmpty {
                    Button(action: onInstallTools) {
                        RuntimeChoice(
                            title: "Install Developer Tools",
                            subtitle: "An agent installs \(server.missing.map(\.title).formatted()).",
                            symbol: "shippingbox")
                    }
                }
                if hasTools {
                    Button(action: onFixWithAgent) {
                        RuntimeChoice(
                            title: "Fix with Agent",
                            subtitle: "An agent on this Mac finds and fixes the problem over SSH.",
                            symbol: "wrench.and.screwdriver")
                    }
                }
            }
            .buttonStyle(.plain)
        }
    }

    struct SSHServerAddressView: View {
        @Binding var host: String
        @Binding var user: String
        @Binding var port: String
        @Binding var version: String
        let deploying: Bool
        let configured: [String]
        let onSelectConfiguredHost: (String) -> Void

        var body: some View {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text("Server address").font(.headline)
                        Spacer()
                        if !configured.isEmpty {
                            Menu("Saved SSH hosts") {
                                ForEach(configured, id: \.self) { name in
                                    Button(name) { onSelectConfiguredHost(name) }
                                }
                            }.fixedSize()
                        }
                    }
                    TextField("Server address", text: $host, prompt: Text("192.0.2.10 or server.example.com"))
                        .labelsHidden()
                }
                VStack(alignment: .leading, spacing: 7) {
                    Text("Username").font(.headline)
                    TextField("Username", text: $user, prompt: Text("For example, ubuntu"))
                        .labelsHidden()
                    Text("Leave blank to use your SSH settings or Mac username.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                DisclosureGroup("Advanced settings") {
                    Grid(alignment: .leading, verticalSpacing: 8) {
                        GridRow {
                            Text("SSH port")
                            TextField("SSH port", text: $port, prompt: Text("Default (usually 22)"))
                                .labelsHidden()
                        }
                        if !deploying {
                            GridRow {
                                Text("Runtime version")
                                TextField("Runtime version", text: $version).labelsHidden()
                            }
                        }
                    }.padding(.top, 8)
                }
                Divider()
                Label(
                    deploying
                        ? "Sign in to check the server’s processor, then choose a runtime archive from this Mac."
                        : "Flowcy will use the runtime on your server or install the signed preview if needed.",
                    systemImage: deploying ? "arrow.up.doc" : "arrow.down.circle"
                )
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .textFieldStyle(.roundedBorder).controlSize(.large)
        }
    }

    struct SSHSignInMethodsView: View {
        @Binding var method: SSHSignIn
        let keyFile: URL?
        let hasSavedPassword: Bool
        let canUseTouchID: Bool
        let onChooseKey: () -> Void
        let onForgetPassword: () -> Void

        var body: some View {
            VStack(alignment: .leading, spacing: 10) {
                option(
                    .password,
                    "Password",
                    hasSavedPassword
                        ? (canUseTouchID
                            ? "Saved in Keychain. Unlock with Touch ID to sign in."
                            : "Saved in Keychain. Unlock with your Mac password to sign in.")
                        : "Enter your server password when prompted.",
                    hasSavedPassword && canUseTouchID ? "touchid" : "lock.fill"
                )
                option(
                    .key, "Private key file", "Use a .pem file or an OpenSSH key from this Mac.", "key.fill")
                option(
                    .automatic, "SSH settings", "Use your saved SSH configuration or agent in Terminal.",
                    "terminal.fill")
                Label(
                    "Only connect to a server you trust. This Mac will have full access to its runtime.",
                    systemImage: "shield.lefthalf.filled"
                )
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.top, 6)
            }
        }

        private func option(
            _ value: SSHSignIn, _ name: LocalizedStringKey, _ detail: LocalizedStringKey, _ icon: String
        ) -> some View {
            let selected = method == value
            return VStack(alignment: .leading, spacing: 8) {
                Button {
                    method = value
                } label: {
                    HStack(spacing: 14) {
                        Image(systemName: icon).font(.title2).foregroundStyle(.tint).frame(width: 28)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(name).font(.headline)
                            Text(detail).foregroundStyle(.secondary).fixedSize(
                                horizontal: false, vertical: true)
                        }
                        Spacer()
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.title2).foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                if selected && value == .password && hasSavedPassword {
                    HStack(spacing: 10) {
                        Label(
                            canUseTouchID ? "Saved in Keychain (Touch ID)" : "Saved in Keychain",
                            systemImage: canUseTouchID ? "touchid" : "key.fill"
                        )
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        Spacer()
                        Button("Forget…", role: .destructive, action: onForgetPassword)
                            .controlSize(.small)
                    }
                    .padding(.leading, 42)
                }
                if selected && value == .key {
                    HStack {
                        Button(keyFile == nil ? "Choose File…" : "Change…", action: onChooseKey)
                        if let keyFile {
                            Text(keyFile.lastPathComponent).lineLimit(1).truncationMode(.middle).help(
                                keyFile.path)
                        }
                    }.padding(.leading, 42)
                }
            }
            .padding(14)
            .background(
                selected ? Color.accentColor.opacity(0.08) : Color.primary.opacity(0.035),
                in: .rect(cornerRadius: 14)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14).strokeBorder(
                    selected ? Color.accentColor : Color.secondary.opacity(0.2), lineWidth: selected ? 1.5 : 1
                ))
        }
    }

    struct SSHQuestion: View {
        let host: String
        let prompt: SSHSignInPrompt
        let note: String?
        let canUseTouchID: Bool
        let answer: (SSHPromptReply?) -> Void
        @State private var secret = ""
        @State private var saveInKeychain = true
        @FocusState private var focused: Bool

        private var fieldLabel: LocalizedStringKey {
            switch prompt {
            case .passphrase: "Key passphrase"
            case .password: "Server password"
            case .challenge, .fingerprint: "Your answer"
            }
        }

        var body: some View {
            VStack(spacing: 18) {
                Image(systemName: "lock.shield.fill").font(.system(size: 42)).foregroundStyle(.tint)
                if case .fingerprint(let fingerprint) = prompt {
                    Text("Trust this server?").font(.title.bold())
                    Text(
                        "Ask the owner of \(host) for its fingerprint. Continue only if it matches this one.")
                    Text(fingerprint).font(.body.monospaced()).textSelection(.enabled)
                    HStack {
                        Button("Cancel", role: .cancel) { answer(nil) }
                        Button("Trust and Continue") { answer(SSHPromptReply("yes")) }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    Text(prompt == .passphrase ? "Unlock your private key" : "Sign in to \(host)").font(
                        .title.bold())
                    if let note {
                        Text(note).foregroundStyle(.secondary)
                    }
                    if case .challenge(let challenge) = prompt {
                        Text("The server is asking for more information.").foregroundStyle(.secondary)
                        Text(verbatim: challenge)
                    }
                    SecureField(fieldLabel, text: $secret)
                        .textFieldStyle(.roundedBorder).focused($focused).frame(maxWidth: 320)
                    if prompt == .password {
                        Toggle(
                            canUseTouchID
                                ? "Save in Keychain (unlock with Touch ID)"
                                : "Save password in Keychain",
                            isOn: $saveInKeychain
                        )
                        .toggleStyle(.checkbox)
                        Text(
                            saveInKeychain
                                ? (canUseTouchID
                                    ? "Stored in Keychain on this Mac and protected by Touch ID."
                                    : "Stored in Keychain on this Mac.")
                                : "Flowcy won’t save this information."
                        )
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    } else {
                        Text("Flowcy won’t save this information.").foregroundStyle(.secondary)
                    }
                    HStack {
                        Button("Cancel", role: .cancel) { answer(nil) }
                        Button("Continue") {
                            let value = secret
                            secret = ""
                            answer(SSHPromptReply(value, saveInKeychain: prompt == .password && saveInKeychain))
                        }
                        .disabled(secret.isEmpty)
                        .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    }
                }
            }
            .controlSize(.large)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 440).padding(24)
            .onAppear { focused = true }
        }
    }
#endif
