import RuntimeProtocol
import SwiftUI
#if os(iOS)
import SafariServices
#endif

struct RuntimeSignIn: View {
    @Environment(\.dismiss) private var dismiss
    let machine: ExecutionMachine
    let client: RuntimeClient
    var login: (RuntimeLogin, ExecutionMachine) async throws -> RuntimeLoginPrompt = { operation, machine in
        guard let value = try await RuntimeDirectory.shared.request(.login(operation), on: machine).login else {
            throw RuntimeFailure("Missing sign-in response")
        }
        return value
    }
    @State private var id = UUID()
    @State private var manual = false
    @State private var showTerminal = false
    @State private var browserError: String?
    @State private var browserURL: URL?
    @State private var returned = false
    @State private var prompt = RuntimeLoginPrompt()
    @State private var pendingInput = Data()
    @State private var pendingCallback: String?
    @State private var terminalSize: RuntimeTerminalSize?
    @State private var method = ""
    @State private var fields: [String: String] = [:]
    @State private var failure: String?
    @State private var busy = false
    @State private var active = true
    @State private var actionRevision = 0

    private var authorization: URL? {
        guard !prompt.finished, prompt.methods.isEmpty else { return nil }
        return prompt.links.first { LoginRedirect(authorization: $0) != nil }
    }
    private var interactive: Bool { prompt.interactive && client.id != .codex && !prompt.finished }
    private var selected: RuntimeLoginMethod? { prompt.methods.first { $0.id == method } }
    @Environment(\.openURL) private var openURL
    @State private var callback = RuntimeLoginListener()

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    ProviderIcon(provider: client.id)
                    VStack(alignment: .leading) {
                        Text(verbatim: "\(client.name) · \(client.accountName)").font(.headline)
                        Text("Signing in on \(machine.name) over your paired connection.").foregroundStyle(.secondary)
                            #if os(iOS)
                            .font(.footnote)
                            #endif
                    }
                }
                Divider()
                if prompt.finished && prompt.error == nil {
                    ContentUnavailableView("Sign-in complete", systemImage: "checkmark.circle",
                        description: Text("This account is configured on \(machine.name)."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    if !prompt.methods.isEmpty { methods }
                    if let url = authorization, !showTerminal {
                        browserAuthorization(url)
                    } else if client.id == .codex, !prompt.finished, let code = deviceCode, let url = prompt.links.first {
                        deviceAuthorization(code, url: url)
                    } else {
                        providerOutput
                    }
                    if let error = browserError ?? failure ?? prompt.error {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    }
                    if !interactive { Spacer(minLength: 0) }
                    alternatives
                }
            }
            #if os(iOS)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .navigationBarTitleDisplayMode(.inline)
            #else
            .padding(20)
            #endif
            .navigationTitle("Sign In")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(prompt.finished ? "Done" : "Cancel") { dismiss() }
                        .keyboardShortcut(interactive ? nil : .cancelAction)
                }
            }
            .sensoryFeedback(.success, trigger: prompt.finished) { _, done in done && prompt.error == nil }
            .sensoryFeedback(.selection, trigger: manual)
            .sensoryFeedback(.impact(weight: .light), trigger: browserURL)
            #if os(iOS)
            .sheet(isPresented: Binding(get: { browserURL != nil }, set: { if !$0 { browserURL = nil } })) {
                if let browserURL { LoginSafari(url: browserURL).ignoresSafeArea() }
            }
            #endif
            .task(id: "\(id)-\(actionRevision)") { await follow() }
            .onDisappear {
                active = false
                pendingInput.removeAll()
                callback.stop()
                let session = id
                Task { _ = try? await login(.cancel(session), machine) }
            }
        }.runtimeSize()
    }

    private func browserAuthorization(_ url: URL) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "safari").font(.system(size: 38)).foregroundStyle(.tint)
            Text("Sign in with \(client.name)").font(.title2.weight(.semibold))
            Text("Approve access for \(machine.name) in your browser. Keep this sheet open until sign-in finishes.")
                .foregroundStyle(.secondary).frame(maxWidth: 340)
            if returned {
                ProgressView("Finishing sign-in…")
            } else {
                Button("Open \(url.host ?? "sign-in page")", systemImage: "arrow.up.right.square") { open(url) }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(busy)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var alternatives: some View {
        if authorization != nil && interactive {
            Button(showTerminal ? "Back to Browser Sign-In" : "Show Terminal") { showTerminal.toggle() }
                .frame(maxWidth: .infinity)
        }
        if client.id == .codex || (client.id.isAntigravity && prompt.interactive) {
            if manual || (client.id == .codex && deviceCode != nil && authorization == nil) {
                Button("Use Browser Sign-In") { restart(manual: false) }
                    .frame(maxWidth: .infinity).disabled(busy)
            } else {
                Button(client.id == .codex ? "Use Device Code Instead" : "Enter a Code Instead") { restart(manual: true) }
                    .frame(maxWidth: .infinity).disabled(busy || (!prompt.interactive && failure == nil))
            }
        }
    }

    private func restart(manual: Bool) {
        callback.stop()
        busy = true
        let session = id
        Task {
            do {
                _ = try await login(.cancel(session), machine)
                guard active else { return }
                self.manual = manual
                prompt = RuntimeLoginPrompt()
                pendingInput.removeAll()
                terminalSize = nil
                showTerminal = false
                returned = false
                browserError = nil
                failure = nil
                pendingCallback = nil
                id = UUID()
                actionRevision = 0
            } catch {
                failure = error.localizedDescription
            }
            busy = false
        }
    }

    private var deviceCode: String? {
        prompt.transcript.split(whereSeparator: \.isWhitespace)
            .first { $0.wholeMatch(of: /[A-Z0-9]{4,6}-[A-Z0-9]{4,6}/) != nil }.map(String.init)
    }

    private func deviceAuthorization(_ code: String, url: URL) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "person.badge.key").font(.system(size: 34)).foregroundStyle(.tint)
            Text("Authorize Codex").font(.title2.weight(.semibold))
            Text("Open the sign-in page on this device and enter the code for \(machine.name).")
                .multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 340)
            Text(verbatim: code).font(.title.monospaced().weight(.semibold)).tracking(2)
                .textSelection(.enabled).privacySensitive()
                .padding(.horizontal, 20).padding(.vertical, 10)
                .background(.quaternary, in: .rect(cornerRadius: 10))
            Button("Open \(url.host ?? "sign-in page")", systemImage: "arrow.up.right.square") { openURL(url) }
                .buttonStyle(.borderedProminent).controlSize(.large)
            Text("Keep this window open. Never share the code.").font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var providerOutput: some View {
        if interactive {
            RuntimeLoginTerminal(prompt: prompt, send: type, resize: { terminalSize = $0 }, openLink: open)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(10)
                .background(Color.loginTerminalBackground, in: .rect(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
                .privacySensitive()
        } else if !prompt.transcript.isEmpty {
            ScrollView {
                Text(verbatim: prompt.transcript).font(.callout.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .privacySensitive()
        } else if !prompt.finished && prompt.methods.isEmpty && failure == nil {
            ProgressView("Waiting for \(client.name)…").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        ForEach(prompt.finished ? [] : prompt.links, id: \.self) { url in
            Button("Open \(url.host ?? "sign-in page") on this device ↗") {
                open(url)
            }.buttonStyle(.borderless)
        }
    }

    private func open(_ url: URL) {
        if let target = LoginRedirect(authorization: url) {
            browserError = nil
            callback.start(target, ready: {
                #if os(iOS)
                browserURL = url
                #else
                openURL(url)
                #endif
            }, receive: { path in
                browserURL = nil
                returned = true
                pendingCallback = path
                drain()
            }, failed: { browserError = "The local sign-in port is busy. Close other sign-in windows and try again." })
        } else {
            openURL(url)
        }
    }

    @ViewBuilder private var methods: some View {
        Picker("Sign-in method", selection: $method) {
            ForEach(prompt.methods) { Text(verbatim: $0.name).tag($0.id) }
        }.onChange(of: method) { fields = [:] }
        if let selected {
            ForEach(selected.fields, id: \.name) { field in
                SecureField(field.label ?? field.name, text: Binding(
                    get: { fields[field.name] ?? "" },
                    set: { fields[field.name] = $0 }
                ))
                    .textFieldStyle(.roundedBorder)
            }
            Button("Continue") {
                drain(choice: .choose(id, method: selected.id, values: fields))
                fields = [:]
            }
            .buttonStyle(.borderedProminent).disabled(busy)
        }
    }

    private func type(_ bytes: Data) {
        guard active, interactive else { return }
        pendingInput.append(bytes)
        drain()
    }

    private func drain(choice: RuntimeLogin? = nil) {
        guard active, !busy else { return }
        busy = true
        Task {
            defer {
                busy = false
                actionRevision += 1
            }
            do {
                if let choice { try await request(choice) }
                while active && !prompt.finished {
                    if let path = pendingCallback {
                        pendingCallback = nil
                        try await request(.callback(id, path: path))
                    } else if interactive, !pendingInput.isEmpty {
                        // Batch rapid keystrokes and split pastes at the runtime's input limit.
                        let bytes = Data(pendingInput.prefix(4096))
                        pendingInput.removeFirst(bytes.count)
                        try await request(.input(id, bytes))
                    } else {
                        break
                    }
                }
            } catch {
                if returned {
                    returned = false
                    browserError = error.localizedDescription
                } else {
                    failure = signInFailure(error)
                }
            }
            pendingInput.removeAll()
            pendingCallback = nil
        }
    }

    private func request(_ operation: RuntimeLogin) async throws {
        let session = id
        let revision = actionRevision
        let value = try await login(operation, machine)
        guard active, session == id else { return }
        try Task.checkCancellation()
        if case .poll = operation, busy || revision != actionRevision { return }
        prompt = value
        if value.finished {
            browserURL = nil
            browserError = nil
            callback.stop()
        }
        failure = nil
        if !value.methods.contains(where: { $0.id == method }) { method = value.methods.first?.id ?? "" }
    }

    private func follow() async {
        do {
            if actionRevision == 0 {
                try await request(.start(id, client.id, account: client.active, manual: manual))
            }
            // Pick up the first screen and post-input redraws promptly, then poll at idle speed.
            var delay = Duration.milliseconds(50)
            while active, !prompt.finished, prompt.methods.isEmpty {
                try await Task.sleep(for: delay)
                guard !busy else { return }
                do {
                    try await request(.poll(id, size: terminalSize))
                    delay = .milliseconds(450)
                } catch is URLError {
                    guard !Task.isCancelled else { return }
                    failure = "Reconnecting to the runtime…"
                    delay = .seconds(2)
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            failure = signInFailure(error)
        }
    }

    private func signInFailure(_ error: Error) -> String {
        // Older runtimes attempted the registry agent's server-local onboarding flow.
        if client.id == .acp("antigravity-acp"), !prompt.interactive,
           (error as? RuntimeFailure)?.message == "The ACP client rejected sign-in." {
            return String(localized: "Update the Linux runtime on \(machine.name) to use Google Antigravity browser sign-in.", bundle: .module)
        }
        return error.localizedDescription
    }
}

#if os(iOS)
private struct LoginSafari: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
#endif
