import RxCodeCore
import SwiftUI

struct ContainerRegistriesView: View {
    @Environment(ContainersModel.self) private var model
    @State private var signingOut: RegistryEndpoint?
    @State private var removing: RegistryEndpoint?

    var body: some View {
        VStack(spacing: 0) {
            ContainerHeading(icon: "server.rack", title: "Image registries",
                             subtitle: "Apple container uses the matching login for pulls and pushes.") {
                Button("Add Registry…", systemImage: "plus") { model.sheet = .addRegistry }
                    .buttonStyle(.borderedProminent)
            }
            ClaudeThemeDivider()
            Form {
                Section("Built-in") {
                    ForEach(RegistryEndpoint.presets) { row($0) }
                }
                let custom = model.registries.filter { !RegistryEndpoint.presets.contains($0) }
                if !custom.isEmpty {
                    Section("Custom") {
                        ForEach(custom) { row($0) }
                    }
                }
                if model.logins == nil && !model.loading {
                    Label("Couldn’t read saved logins. Check Apple container in Runtime.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }
            }.formStyle(.grouped)
        }
        .confirmationDialog("Sign out of \(signingOut?.host ?? "")?", isPresented: Binding(
            get: { signingOut != nil }, set: { if !$0 { signingOut = nil } }
        ), titleVisibility: .visible, presenting: signingOut) { endpoint in
            Button("Sign Out", role: .destructive) {
                model.systemAction("Sign Out of " + endpoint.host) { try await model.system.logout(from: endpoint) }
            }
        } message: { _ in
            Text("This removes the saved login from Apple container for all apps on this Mac using your account.")
        }
        .confirmationDialog("Remove \(removing?.host ?? "") from RxCode?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { endpoint in
            Button("Remove Registry", role: .destructive) { model.forget(endpoint) }
        } message: { _ in
            Text("Local images and containers will stay on this Mac.")
        }
    }

    private func row(_ endpoint: RegistryEndpoint) -> some View {
        let saved = model.logins?.contains(endpoint)
        let preset = RegistryEndpoint.presets.contains(endpoint)
        return HStack(spacing: 12) {
            ContainerSymbol(icon: endpoint == .docker ? "shippingbox" : endpoint == .github ? "chevron.left.forwardslash.chevron.right" : "server.rack",
                            color: endpoint == .github ? ClaudeTheme.statusRunning : ClaudeTheme.accent)
            VStack(alignment: .leading, spacing: 3) {
                Text(endpoint.name).font(.headline)
                Text(preset ? endpoint.host : "Custom registry").font(.callout).foregroundStyle(ClaudeTheme.textSecondary)
            }.lineLimit(1).truncationMode(.middle).help(endpoint.host)
            Spacer()
            ContainerBadge(text: saved.map { $0 ? "Login saved" : "No login" } ?? (model.loading ? "Checking…" : "Unknown"),
                           color: saved == true ? ClaudeTheme.statusSuccess : ClaudeTheme.textSecondary)
            Button(saved == true ? "Change Login…" : "Sign In…") { model.sheet = .login(endpoint) }
                .disabled(model.loading)
            if saved == true {
                Button("Sign Out…", role: .destructive) { signingOut = endpoint }
            } else if !preset {
                Button("Remove…", role: .destructive) { removing = endpoint }
                    .disabled(model.loading)
            }
        }.padding(.vertical, 6)
    }
}

struct AddRegistrySheet: View {
    @Environment(ContainersModel.self) private var model
    @State private var address = ""
    private var endpoint: RegistryEndpoint? { RegistryEndpoint(address.trimmingCharacters(in: .whitespacesAndNewlines)) }
    private var duplicate: Bool { endpoint.map(model.registries.contains) ?? false }

    var body: some View {
        Form {
            Section {
                TextField("Host", text: $address, prompt: Text("registry.example.com:5000"))
                if duplicate {
                    Text("This registry is already listed.").foregroundStyle(ClaudeTheme.statusError)
                } else if !address.isEmpty && endpoint == nil {
                    Text("Enter a domain, localhost or a host with a valid port.").foregroundStyle(ClaudeTheme.statusError)
                }
            } header: {
                Label("Custom registry", systemImage: "server.rack")
            } footer: {
                Text("Use the HTTPS host and optional port without a URL scheme or repository path. You can sign in after adding the registry.")
            }
        }
        .formStyle(.grouped)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Add Registry") {
                    guard let endpoint, !duplicate else { return }
                    model.remember(endpoint)
                    model.sheet = nil
                    model.notice = "Added " + endpoint.host
                }.disabled(endpoint == nil || duplicate)
            }
        }
    }
}

struct RegistryLoginSheet: View {
    @Environment(ContainersModel.self) private var model
    let endpoint: RegistryEndpoint
    let retry: ContainerAction?
    @State private var username = ""
    @State private var token = ""

    var body: some View {
        Form {
            Section {
                TextField(endpoint == .docker ? "Docker ID" : "Username", text: $username)
                SecureField(RegistryEndpoint.presets.contains(endpoint) ? "Personal access token" : "Token or password", text: $token)
                switch endpoint {
                case .docker:
                    Link("Create a Docker Hub token", destination: URL(string: "https://app.docker.com/settings/personal-access-tokens")!)
                case .github:
                    Link("Create a classic GitHub token", destination: URL(string: "https://github.com/settings/tokens/new?scopes=read:packages")!)
                default: EmptyView()
                }
            } header: {
                Label(endpoint.host, systemImage: "lock.shield").textSelection(.enabled)
            } footer: {
                switch endpoint {
                case .docker:
                    Text("Use a Docker personal access token with read access for pulls and write access for pushes. Apple container can’t use Docker CLI browser sign-in.")
                case .github:
                    Text("Use a classic personal access token with read:packages for pulls or write:packages for pushes. Authorize SSO if your organization requires it.")
                default:
                    Text("Only enter credentials issued for this registry. Apple container connects over HTTPS.")
                }
            }
            Section {
                if let target = retry?.transferTarget {
                    LabeledContent(retry?.title ?? "Retry", value: target.id)
                    if case .publish = retry { Text("Retrying the push can replace a remote tag.") }
                }
                Text("Apple container saves this login for pulls and pushes. Registry browsing remains public.")
                    .foregroundStyle(ClaudeTheme.textSecondary)
            }
        }
        .formStyle(.grouped)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(retry == nil ? "Sign In" : "Sign In and Retry") {
                    let credential = token
                    token = ""
                    model.systemAction("Sign In to " + endpoint.host, retry: retry) { [username] in
                        try await model.system.login(to: endpoint, username: username, token: credential)
                        model.remember(endpoint)
                    }
                }.disabled(token.isEmpty || username.isEmpty)
            }
        }
    }
}

/// Keep fully qualified references editable, including hosts that haven't been saved.
struct RegistryImageField: View {
    @Environment(ContainersModel.self) private var model
    let title: String
    @Binding var input: String

    var body: some View {
        HStack {
            TextField(title, text: $input, prompt: Text("registry.example.com/team/app:stable"))
            Menu("Choose Registry", systemImage: "server.rack") {
                ForEach(model.registries) { endpoint in
                    Button(endpoint.name) {
                        input = endpoint.qualifying(input)
                    }
                }
            }.fixedSize()
        }
    }
}
