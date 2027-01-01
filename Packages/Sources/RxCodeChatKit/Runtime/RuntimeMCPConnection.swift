import AuthenticationServices
import RuntimeProtocol
import RxCodeCore
import SwiftUI

extension MCPMarketplaceClient.Entry {
    var needsRuntimeConnection: Bool {
        authType != "none" || !fields.isEmpty || config.headers?.isEmpty == false || config.env?.isEmpty == false
    }

    func runtimeCredentials(_ values: [String: String]) throws -> RuntimeMCPCredentials {
        var credentials = RuntimeMCPCredentials()
        credentials.headers = config.headers ?? [:]
        credentials.environment = config.env ?? [:]
        for field in fields {
            guard let raw = values[field.id], !raw.isEmpty else {
                if field.required { throw RuntimeFailure("Enter \(field.label).") }
                continue
            }
            let value = (field.prefix ?? "") + raw
            switch field.target {
            case .header:
                credentials.headers = credentials.headers.filter { $0.key.caseInsensitiveCompare(field.key) != .orderedSame }
                credentials.headers[field.key] = value
            case .query: credentials.query[field.key] = value
            case .env: credentials.environment[field.key] = value
            case .arg: credentials.arguments += [field.key, value]
            }
        }
        return credentials
    }
}

struct RuntimeMCPSetup: Identifiable {
    let item: RuntimeResource
    var entry: MCPMarketplaceClient.Entry?
    var existing = false
    var id: UUID { item.id }
}

struct RuntimeMCPConnection: View {
    let machine: ExecutionMachine
    let setup: RuntimeMCPSetup
    let saved: (RuntimeResource) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.webAuthenticationSession) private var browser
    @State private var values: [String: String] = [:]
    @State private var clientID = ""
    @State private var bearer = ""
    @State private var manualOAuth = true
    @State private var busy = false
    @State private var failure: String?

    private var entry: MCPMarketplaceClient.Entry? { setup.entry }
    private var metadata: MCPMarketplaceMetadata? { try? entry?.record(client: .init()).marketplace }
    private var oauth: Bool { entry.map { $0.authType == "oauth" } ?? manualOAuth }
    private var canSave: Bool {
        if oauth && metadata?.oauth?.mode == "static" && clientID.isEmpty { return false }
        if entry == nil && !manualOAuth && bearer.isEmpty { return false }
        return (entry?.fields ?? []).allSatisfy { !$0.required || values[$0.id]?.isEmpty == false }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Runtime", value: machine.name)
                    LabeledContent("Access", value: "All agents")
                    Text(verbatim: setup.item.content).font(.callout.monospaced()).textSelection(.enabled)
                } header: {
                    Text(entry?.title ?? setup.item.name)
                } footer: {
                    if entry?.needsRuntimeConnection != false {
                        Text("The credentials you enter here are saved on \(machine.name) for all agents on that runtime.")
                    }
                }
                if entry?.needsRuntimeConnection != false {
                    Section("Authentication") {
                        if let instructions = metadata?.instructions { MarkdownContentView(text: instructions) }
                        if entry == nil {
                            Picker("Method", selection: $manualOAuth) {
                                Text("OAuth").tag(true)
                                Text("Bearer token").tag(false)
                            }
                        }
                        if oauth {
                            Text("Continue in your browser to authorize this runtime.")
                            TextField(metadata?.oauth?.mode == "static" ? "Client ID" : "Client ID (optional)", text: $clientID)
                            Text("Callback: \(MCPOAuthFlow.redirectURI)").font(.caption).textSelection(.enabled)
                        } else if entry == nil {
                            SecureField("Bearer token", text: $bearer)
                        }
                        ForEach(entry?.fields ?? []) { field in
                            let binding = Binding(get: { values[field.id] ?? "" }, set: { values[field.id] = $0 })
                            if field.secret { SecureField(field.label, text: binding) }
                            else { TextField(field.label, text: binding) }
                            if let text = field.description { MarkdownContentView(text: text) }
                        }
                        if let url = metadata?.keyURL, url.scheme == "https" {
                            Link("Get credentials", destination: url)
                        }
                    }
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif
                }
            }
            .formStyle(.grouped)
            .navigationTitle(setup.existing ? "Connect MCP Server" : "Install MCP Server")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(oauth ? "Sign In" : setup.existing ? "Connect" : "Install") { connect() }
                        .disabled(!canSave)
                }
            }
        }
        .runtimeSize()
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .overlay {
            if busy {
                ProgressView(oauth ? "Signing in…" : "Connecting…").padding()
                    .background(.regularMaterial, in: .rect(cornerRadius: 12))
            }
        }
        .onAppear { clientID = metadata?.oauth?.clientId ?? "" }
        .sensoryFeedback(.error, trigger: failure) { $1 != nil }
        .sensoryFeedback(.impact(weight: .light), trigger: busy) { $1 }
        .alert("Couldn’t connect", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(failure ?? "") }
    }

    private func connect() {
        busy = true
        Task {
            defer { busy = false }
            do {
                var credentials = try entry?.runtimeCredentials(values) ?? .init()
                let item = setup.item
                if oauth {
                    guard let url = URL(string: item.content), url.scheme == "https" else {
                        throw RuntimeFailure("OAuth requires an HTTPS server.")
                    }
                    let flow = MCPOAuthFlow()
                    let authorization = try await flow.begin(for: .init(serverName: item.name, resource: url),
                        clientID: clientID.isEmpty ? nil : clientID, configuration: metadata?.oauth)
                    let callback = try await browser.authenticate(using: authorization.url, callback: .customScheme("rxcode"),
                        preferredBrowserSession: .ephemeral, additionalHeaderFields: [:])
                    let token = try await flow.redeem(authorization, callback: callback)
                    credentials.headers["Authorization"] = "Bearer " + token.accessToken
                    credentials.refreshToken = token.refreshToken
                    credentials.expiresAt = token.expiresAt
                    credentials.tokenEndpoint = token.tokenEndpoint
                    credentials.clientID = token.clientID
                } else if entry == nil {
                    credentials.headers["Authorization"] = "Bearer " + bearer
                }
                let command: RuntimeCommand = entry?.needsRuntimeConnection == false
                    ? .editResource(item.id, replacement: item, revision: nil)
                    : .connectMCP(item, credentials: credentials, revision: setup.existing ? try item.revision() : nil)
                let reply = try await RuntimeDirectory.shared.request(command, on: machine)
                guard let installed = reply.resources?.first else { throw RuntimeFailure("Reload this runtime.") }
                saved(installed)
                dismiss()
            } catch ASWebAuthenticationSessionError.canceledLogin {
                return
            } catch { failure = error.localizedDescription }
        }
    }
}
