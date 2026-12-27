#if os(macOS)
    import Foundation
    import RuntimeProtocol
    import SwiftUI

    public struct RuntimeSSHSetup: View {
        public typealias Authentication = ([String], @escaping (Int32) -> Void) -> AnyView
        @Environment(\.dismiss) private var dismiss
        @Environment(\.runtimeTools) private var tools
        private let repairing: RuntimeRepairTarget?
        private let authenticate: Authentication
        private let done: (() -> Void)?
        private let passwordStore: any SSHPasswordStoring
        @State private var host = ""
        @State private var user = ""
        @State private var port = ""
        @State private var version = RuntimeDistribution.preview
        @State private var step = ""
        @State private var error: String?
        @State private var terminal: SSHConnection?
        @State private var running = false
        @State private var configured: [String] = []
        @State private var result: String?
        @State private var job: Task<Void, Never>?
        @State private var choosingMethod = false
        @State private var method: SSHSignIn = .password
        @State private var keyFile: URL?
        @State private var choosingKey = false
        @State private var prompt: SSHSignInPrompt?
        @State private var promptNote: String?
        @State private var reply: CheckedContinuation<SSHPromptReply?, Never>?
        @State private var hasSavedPassword = false
        @State private var confirmingForgetPassword = false
        /// Setup owns the connection until an agent window takes it.
        @State private var connected: SSHConnection?
        @State private var server = ServerInfo()
        @State private var machine: ExecutionMachine?
        @State private var request: RuntimeRepairRequest?
        @State private var updating = false
        @State private var confirmingUpdate = false

        private var deploying: Bool { repairing?.deployLocalBuild == true }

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

        public init(done: (() -> Void)? = nil, authenticate: @escaping Authentication) {
            self.authenticate = authenticate
            self.done = done
            self.passwordStore = KeychainSSHPasswordStore.shared
            repairing = nil
        }

        init(
            repairing target: RuntimeRepairTarget, done: @escaping () -> Void,
            authenticate: @escaping Authentication,
            passwordStore: any SSHPasswordStoring = KeychainSSHPasswordStore.shared
        ) {
            self.authenticate = authenticate
            self.done = done
            self.passwordStore = passwordStore
            repairing = target
            let machine = target.machine
            _machine = State(initialValue: machine)
            _host = State(initialValue: machine.sshHost ?? "")
            _user = State(initialValue: machine.sshUser ?? "")
            _port = State(initialValue: machine.sshPort.map(String.init) ?? "")
            _choosingMethod = State(initialValue: machine.sshHost != nil)
            let saved = machine.sshPasswordAccount.map { passwordStore.hasPassword(for: $0) } ?? false
            _hasSavedPassword = State(initialValue: saved)
            // A saved SSH host has no username of its own here unless a Keychain password exists for it.
            _method = State(
                initialValue: machine.sshHost != nil && machine.sshUser == nil && !saved
                    ? .automatic : .password)
        }

        #if DEBUG
            /// Shows the signed-in page when a version is given. Never connects.
            init(
                previewing target: RuntimeRepairTarget, version: String?, lingers: Bool = false,
                missing: [ServerTool] = []
            ) {
                self.init(repairing: target, done: {}, authenticate: { _, _ in AnyView(EmptyView()) })
                guard let version, let host = target.machine.sshHost else { return }
                _server = State(initialValue: ServerInfo(
                    architecture: "x86_64", version: version, lingers: lingers, missing: missing))
                _connected = State(
                    initialValue: try? SSHConnection(
                        host: host, port: "", user: target.machine.sshUser ?? "", method: .password, keyFile: nil))
            }
        #endif

        public var body: some View {
            // Keep the cleanup handler mounted when switching from SSH setup to agent selection.
            ZStack {
                if let request, let tools {
                    tools.repair(request, RuntimeRepairActions(
                        close: { finishSetup(for: request)?() },
                        takeConnection: { finishSetup(for: request) }
                    ))
                } else {
                    setup
                }
            }
            .onDisappear {
                cancel()
                disconnect()
            }
        }

        private var setup: some View {
            VStack(spacing: 0) {
                if let result {
                    ContentUnavailableView {
                        Label("Server connected", systemImage: "checkmark.circle.fill").foregroundStyle(
                            .green)
                    } description: {
                        Text(result)
                    } actions: {
                        Button("Done", action: close).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if deploying, let connected {
                    LocalRuntimeDeployment(address: connected.address, server: server) { build in
                        update(local: build)
                    }
                } else if repairing != nil, connected != nil {
                    ScrollView {
                        repairs.frame(maxWidth: 480, alignment: .leading).padding(32).frame(maxWidth: .infinity)
                    }
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 22) {
                            header
                            if choosingMethod { methods } else { address }
                        }
                        .frame(maxWidth: 480, alignment: .leading)
                        .padding(32)
                        .frame(maxWidth: .infinity)
                    }
                    Divider()
                    HStack {
                        if choosingMethod {
                            Button("Back") { choosingMethod = false }
                        }
                        Spacer()
                        Button(!choosingMethod ? "Continue" : repairing == nil ? "Connect & Set Up" : "Connect") {
                            advance()
                        }
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction)
                            .disabled(choosingMethod ? method == .key && keyFile == nil : host.isEmpty)
                    }
                    .controlSize(.large)
                    .padding(.horizontal, 28).padding(.vertical, 16)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
            .disabled(running)
            .navigationTitle(deploying ? "Deploy Local Build" : repairing == nil ? "Set up over SSH" : "Repair over SSH")
            .toolbar {
                if repairing != nil, result == nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", action: close).disabled(running)
                    }
                }
            }
            .navigationBarBackButtonHidden(choosingMethod || running || result != nil)
            .interactiveDismissDisabled(running)
            .overlay {
                if running {
                    ZStack {
                        Color(nsColor: .windowBackgroundColor)
                        if let prompt {
                            SSHQuestion(
                                host: host,
                                prompt: prompt,
                                note: promptNote,
                                canUseTouchID: passwordStore.canUseTouchID,
                                answer: respond
                            )
                            .id(prompt)
                        } else {
                            VStack(spacing: 16) {
                                ProgressView()
                                Text(step).font(.headline)
                                if !updating { Button("Cancel") { cancel() } }
                            }
                        }
                    }
                }
            }
            .task {
                refreshSavedPassword()
                configured = await Task.detached {
                    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
                        ".ssh/config")
                    let content = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
                    let names = content.split(whereSeparator: \.isNewline).flatMap { line -> [String] in
                        let parts = line.prefix { $0 != "#" }.split(whereSeparator: \.isWhitespace)
                        return parts.first?.lowercased() == "host" ? parts.dropFirst().map(String.init) : []
                    }
                    return Set(names.filter(SSHConnection.safe)).sorted()
                }.value
            }
            .onChange(of: choosingMethod) { _, isChoosing in
                if isChoosing { refreshSavedPassword() }
            }
            .fileImporter(isPresented: $choosingKey, allowedContentTypes: [.data]) { selection in
                do {
                    let url = try selection.get()
                    guard url.pathExtension.lowercased() != "pub" else {
                        throw RuntimeFailure(
                            "Choose the private key. A file ending in .pub is the public copy.")
                    }
                    keyFile = url
                } catch { self.error = error.localizedDescription }
            }
            .sheet(item: $terminal) { server in
                VStack(alignment: .leading, spacing: 10) {
                    Text("Sign in with SSH").font(.title2.bold())
                    Text(
                        "If SSH shows a new fingerprint, compare it with the server owner’s copy before typing yes."
                    )
                    .foregroundStyle(.secondary)
                    authenticate(server.authenticate) { status in
                        Task { @MainActor in
                            guard terminal?.id == server.id else { return }
                            terminal = nil
                            guard status == 0 else {
                                error =
                                    "SSH could not sign in. Check your SSH settings and server fingerprint."
                                return
                            }
                            start(server)
                        }
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .confirmationDialog(
                "Update the runtime on \(machine?.name ?? host)?", isPresented: $confirmingUpdate,
                titleVisibility: .visible
            ) {
                Button("Update") { update() }
            } message: {
                Text("The runtime restarts. Pairing, projects and conversations stay on the server.")
            }
            .confirmationDialog(
                "Forget saved SSH password?", isPresented: $confirmingForgetPassword,
                titleVisibility: .visible
            ) {
                Button("Forget Password", role: .destructive) {
                    if let account = currentPasswordAccount {
                        passwordStore.delete(for: account)
                        hasSavedPassword = false
                    }
                }
            } message: {
                Text(
                    "You’ll need to type the password the next time you connect to \(user.isEmpty ? host : "\(user)@\(host)")."
                )
            }
            .sensoryFeedback(.success, trigger: result) { $1 != nil }
            .sensoryFeedback(.error, trigger: error) { $1 != nil }
            .alert(
                deploying ? "Deployment paused" : repairing == nil ? "Setup paused" : "Repair paused",
                isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })
            ) {
                if tools != nil, connected != nil {
                    Button("Fix with Agent") { fix(error) }
                }
                Button("OK", role: .cancel) { if repairing == nil { disconnect() } }
            } message: {
                Text(error ?? "")
            }
        }

        private var repairs: some View {
            SSHRepairChoicesView(
                address: connected?.address ?? host,
                server: server,
                hasTools: tools != nil,
                onUpdate: { confirmingUpdate = true },
                onKeepRunning: { keepRunning() },
                onInstallTools: { installTools() },
                onFixWithAgent: { fix(repairing?.failure) }
            )
        }

        private var header: some View {
            SSHSetupHeaderView(choosingMethod: choosingMethod, host: host, user: user)
        }

        private var address: some View {
            SSHServerAddressView(
                host: $host,
                user: $user,
                port: $port,
                version: $version,
                deploying: deploying,
                configured: configured
            ) { name in
                host = name
                user = ""
                port = ""
                method = .automatic
                keyFile = nil
            }
        }

        private var methods: some View {
            SSHSignInMethodsView(
                method: $method,
                keyFile: keyFile,
                hasSavedPassword: hasSavedPassword,
                canUseTouchID: passwordStore.canUseTouchID,
                onChooseKey: { choosingKey = true },
                onForgetPassword: { confirmingForgetPassword = true }
            )
        }

        private func close() {
            if let done { done() } else { dismiss() }
        }

        /// Detach before dismissal so onDisappear cannot disconnect a running agent.
        private func finishSetup(for request: RuntimeRepairRequest) -> (@MainActor () -> Void)? {
            guard self.request?.id == request.id, let connected else { return nil }
            self.connected = nil
            self.request = nil
            // Keep the last setup instruction visible even after the chat opens.
            if repairing == nil && !server.lingers { result = lingerHelp(for: connected) } else { close() }
            return { Task { _ = try? await connected.command("", exit: true) } }
        }

        private func disconnect() {
            guard let connected else { return }
            self.connected = nil
            Task { _ = try? await connected.command("", exit: true) }
        }

        private func fix(_ failure: String?) {
            guard let connected else { return }
            var check: (@MainActor () async throws -> Void)?
            if let machine {
                check = { try await RuntimeDirectory.shared.refresh(machine) }
            }
            request = RuntimeRepairRequest(
                machine: machine?.name ?? host, address: connected.address, command: connected.agentCommand,
                failure: failure, check: check)
        }

        private func installTools() {
            guard let connected else { return }
            request = RuntimeRepairRequest(
                machine: machine?.name ?? host, address: connected.address, command: connected.agentCommand,
                failure: nil,
                tools: ServerToolSetup(missing: server.missing) { try await connected.missingTools() })
        }

        private static let lingerHelp =
            "Linux still stops the runtime when you sign out. An administrator can fix this on the server with: sudo loginctl enable-linger "

        private func lingerHelp(for connection: SSHConnection) -> String {
            Self.lingerHelp + (connection.user.isEmpty ? "\"$USER\"" : connection.user)
        }

        private func keepRunning() {
            guard let connected else { return }
            running = true
            step = "Turning on lingering…"
            job = Task {
                defer {
                    running = false
                    job = nil
                }
                server.lingers = await connected.enableLingering()
                guard !Task.isCancelled else { return }
                if server.lingers {
                    // It may have stopped at the last logout.
                    _ = try? await connected.command("\"$HOME/.local/bin/rxcode\" start")
                    result = "The runtime now keeps running after you sign out and starts when the server boots."
                } else {
                    error = lingerHelp(for: connected)
                }
            }
        }

        private func update(local: LocalRuntimeArchive? = nil) {
            guard !running, let connected, let machine else { return }
            running = true
            updating = true
            job = Task {
                defer {
                    running = false
                    updating = false
                    job = nil
                }
                do {
                    let installed: String
                    if let local {
                        step = "Uploading and installing \(local.version)…"
                        try await connected.installLocal(local, architecture: server.architecture, identity: machine.id)
                        installed = local.version
                    } else {
                        let (release, archive) = try await download(RuntimeDistribution.preview)
                        step = "Updating the runtime…"
                        try await connected.install(release, archive: archive)
                        installed = release.version
                    }
                    server.version = installed
                    server.lingers = await connected.enableLingering()
                    step = "Checking the encrypted connection…"
                    // The service needs a moment to return to the relay.
                    for attempt in 1...4 {
                        do {
                            try await RuntimeDirectory.shared.refresh(machine)
                            guard RuntimeDirectory.shared.statuses[machine.id]?.version == installed else {
                                throw RuntimeFailure("The server reported a different runtime version.")
                            }
                            break
                        } catch {
                            guard attempt < 4 else {
                                throw RuntimeFailure(
                                    "Installed \(installed), but RxCode couldn’t confirm the version over the encrypted connection. Check the runtime status before retrying.")
                            }
                            try await Task.sleep(for: .seconds(2))
                        }
                    }
                    result =
                        "Runtime \(installed) is running and reachable."
                        + (server.lingers ? "" : " " + lingerHelp(for: connected))
                } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
            }
        }

        private func download(_ version: String) async throws -> (RuntimeDistribution, Data) {
            step = "Downloading and verifying the signed runtime…"
            let prefix = RuntimeDistribution.releases + "runtime-v" + version + "/runtime-manifest.json"
            guard let manifest = URL(string: prefix), let signature = URL(string: prefix + ".sig")
            else { throw URLError(.badURL) }
            let release = try await RuntimeDistribution(
                manifest: URLSession.shared.data(from: manifest).0,
                signature: URLSession.shared.data(from: signature).0,
                architecture: server.architecture, channel: "preview")
            guard release.version == version else { throw RuntimeFailure("Release version mismatch") }
            let archive = try await URLSession.shared.data(from: release.artifact.url).0
            try Task.checkCancellation()
            return (release, archive)
        }

        /// Works while the runtime is stopped, but refuses a server that runs a different one.
        private func inspect(_ connection: SSHConnection, for target: RuntimeRepairTarget) async throws {
            step = "Checking the Linux server…"
            let info = try await connection.command(
                """
                uname -s; uname -m
                printf '%s\\n' "$(cat "$HOME/.local/lib/rxcode/current/VERSION" 2>/dev/null || echo none)"
                timeout 10 "$HOME/.local/bin/rxcode" identity 2>/dev/null || echo none
                if test -e "/var/lib/systemd/linger/$(id -un)"; then echo on; else echo off; fi
                """)
            let parts = info.split(separator: "\n").map(String.init)
            guard parts.count == 5, parts[0] == "Linux", ["x86_64", "aarch64"].contains(parts[1]) else {
                throw RuntimeFailure("Unsupported Linux system")
            }
            if parts[3].count == 64, parts[3] != target.machine.id {
                throw RuntimeFailure("This server runs a different runtime. Check the address and username.")
            }
            if target.deployLocalBuild, parts[3] != target.machine.id {
                throw RuntimeFailure("Start or repair the paired runtime before deploying a local build.")
            }
            try Task.checkCancellation()
            server.architecture = parts[1] == "aarch64" ? "arm64" : parts[1]
            let version = parts[2]
            server.version = LocalRuntimeArchive.isLocalVersion(version)
                || version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil ? version : nil
            server.lingers = parts[4] == "on"
            if tools != nil, !target.deployLocalBuild {
                step = "Checking developer tools…"
                server.missing = (try? await connection.missingTools()) ?? []
                try Task.checkCancellation()
            }
            machine?.sshHost = connection.host
            machine?.sshPort = connection.port == 0 ? nil : connection.port
            machine?.sshUser = connection.user.isEmpty ? nil : connection.user
            connected = connection
        }

        private func advance() {
            disconnect()
            do {
                let server = try SSHConnection(
                    host: host, port: port, user: user,
                    method: choosingMethod ? method : .automatic, keyFile: keyFile)
                host = server.host
                user = server.user
                if !choosingMethod {
                    choosingMethod = true
                } else if method == .automatic {
                    terminal = server
                } else {
                    start(server)
                }
            } catch { self.error = error.localizedDescription }
        }

        private var currentPasswordAccount: String? {
            SSHConnection.passwordAccount(host: host, port: Int(port), user: user)
        }

        private func refreshSavedPassword() {
            if let account = currentPasswordAccount {
                hasSavedPassword = passwordStore.hasPassword(for: account)
            } else {
                hasSavedPassword = false
            }
        }

        private func respond(_ response: SSHPromptReply?) {
            prompt = nil
            promptNote = nil
            reply?.resume(returning: response)
            reply = nil
        }

        private func cancel() {
            job?.cancel()
            respond(nil)
        }

        private func start(_ server: SSHConnection) {
            running = true
            step = "Connecting to \(server.host)…"
            job = Task { await connect(server) }
        }

        private func connect(_ server: SSHConnection) async {
            var signedIn = server.method == .automatic
            defer {
                running = false
                job = nil
            }
            do {
                if server.method != .automatic {
                    try await SSHPasswordAuthenticator.signIn(
                        server,
                        store: passwordStore,
                        onUnlocking: {
                            step = passwordStore.canUseTouchID
                                ? "Confirm with Touch ID…"
                                : "Unlocking saved password…"
                        },
                        prompt: { question, note in
                            guard !Task.isCancelled else { return nil }
                            return await withCheckedContinuation { continuation in
                                reply = continuation
                                promptNote = note
                                prompt = question
                            }
                        }
                    )
                    signedIn = true
                    refreshSavedPassword()
                }
                try Task.checkCancellation()
                if let repairing {
                    try await inspect(server, for: repairing)
                    return
                }
                step = "Checking the Linux server…"
                let info = try await server.command(
                    "set -e; test \"$(uname -s)\" = Linux; systemctl --user show-environment >/dev/null; df -Pk \"$HOME\" | awk 'NR==2 {if ($4 < 524288) exit 1}'; uname -m; test ! -x \"$HOME/.local/bin/rxcode\" || echo installed"
                )
                let parts = info.components(separatedBy: "\n")
                guard let cpu = parts.first, ["x86_64", "aarch64"].contains(cpu) else {
                    throw RuntimeFailure("Unsupported Linux system")
                }
                try Task.checkCancellation()
                if parts.last != "installed" {
                    guard version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil
                    else {
                        throw RuntimeFailure("Enter a published runtime prerelease version.")
                    }
                    guard !RuntimeDistribution.trusted.isEmpty else {
                        throw RuntimeFailure("This build has no trusted runtime signing keys.")
                    }
                    self.server.architecture = cpu == "aarch64" ? "arm64" : cpu
                    let (release, archive) = try await download(version)
                    step = "Installing and starting the user service…"
                    try await server.install(release, archive: archive)
                }
                try Task.checkCancellation()
                step = "Keeping the runtime on after logout…"
                self.server.lingers = await server.enableLingering()
                try Task.checkCancellation()
                step = "Pairing this Mac…"
                let executable = "\"$HOME/.local/bin/rxcode\""
                let id = try await server.command(
                    "set -e; \(executable) start; for i in 1 2 3 4 5; do \(executable) identity 2>/dev/null && exit 0; sleep 1; done; exit 1"
                )
                guard id.count == 64, id.allSatisfy(\.isHexDigit) else {
                    throw RuntimeFailure("Unexpected runtime identity")
                }
                try Task.checkCancellation()
                let directory = RuntimeDirectory.shared
                let key = try directory.identity(id)
                let confirmed = try await server.command(
                    "\(executable) bootstrap \(key.id) \(server.setup.uuidString)")
                guard confirmed == id else { throw RuntimeFailure("Runtime identity changed") }
                try Task.checkCancellation()
                step = "Checking the encrypted connection…"
                let machine = ExecutionMachine(
                    id: id, direct: nil, relay: URL(string: "wss://relaycode.rxlab.app/ws"), name: host,
                    sshHost: host, sshPort: server.port == 0 ? nil : server.port,
                    sshUser: user.isEmpty ? nil : user)
                self.machine = machine
                do { try await directory.refresh(machine) } catch {
                    throw RuntimeFailure(
                        "Installed, not reachable. Check the runtime relay connection and retry.")
                }
                if tools != nil {
                    // Pairing already worked, so a failed check doesn't stop setup.
                    step = "Checking developer tools…"
                    self.server.missing = (try? await server.missingTools()) ?? []
                    try Task.checkCancellation()
                    if !self.server.missing.isEmpty {
                        connected = server
                        installTools()
                        return
                    }
                }
                _ = try? await server.command("", exit: true)
                result =
                    self.server.lingers ? "You can now run agents on this server." : lingerHelp(for: server)
            } catch {
                let cancelled = Task.isCancelled || error is CancellationError
                // Setup can hand its signed-in connection to an agent after a failure.
                if signedIn, !cancelled, repairing == nil, tools != nil {
                    connected = server
                } else {
                    _ = try? await server.command("", exit: true)
                }
                if !cancelled { self.error = error.localizedDescription }
            }
        }
    }
#endif
