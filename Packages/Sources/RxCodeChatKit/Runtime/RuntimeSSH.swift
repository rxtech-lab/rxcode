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
        @State private var reply: CheckedContinuation<String?, Never>?
        /// Stays signed in while the user chooses a repair or an agent works.
        @State private var connected: SSHConnection?
        @State private var server = ServerInfo()
        @State private var machine: ExecutionMachine?
        @State private var request: RuntimeRepairRequest?
        @State private var updating = false
        @State private var confirmingUpdate = false

        struct ServerInfo {
            var architecture = ""
            /// Nil when no managed runtime is installed.
            var version: String?

            var outdated: Bool {
                guard let version else { return true }
                func parts(_ value: String) -> [Int] { value.split(separator: ".").compactMap { Int($0) } }
                return parts(version).lexicographicallyPrecedes(parts(RuntimeDistribution.preview))
            }
        }

        public init(done: (() -> Void)? = nil, authenticate: @escaping Authentication) {
            self.authenticate = authenticate
            self.done = done
            repairing = nil
        }

        init(
            repairing target: RuntimeRepairTarget, done: @escaping () -> Void,
            authenticate: @escaping Authentication
        ) {
            self.authenticate = authenticate
            self.done = done
            repairing = target
            let machine = target.machine
            _machine = State(initialValue: machine)
            _host = State(initialValue: machine.sshHost ?? "")
            _user = State(initialValue: machine.sshUser ?? "")
            _port = State(initialValue: machine.sshPort.map(String.init) ?? "")
            _choosingMethod = State(initialValue: machine.sshHost != nil)
            // A saved SSH host has no username of its own here.
            _method = State(initialValue: machine.sshHost != nil && machine.sshUser == nil ? .automatic : .password)
        }

        #if DEBUG
            /// Shows the signed-in page when a version is given. Never connects.
            init(previewing target: RuntimeRepairTarget, version: String?) {
                self.init(repairing: target, done: {}, authenticate: { _, _ in AnyView(EmptyView()) })
                guard let version, let host = target.machine.sshHost else { return }
                _server = State(initialValue: ServerInfo(architecture: "x86_64", version: version))
                _connected = State(
                    initialValue: try? SSHConnection(
                        host: host, port: "", user: target.machine.sshUser ?? "", method: .password, keyFile: nil))
            }
        #endif

        public var body: some View {
            Group {
                if let request, let tools {
                    tools.repair(request) {
                        disconnect()
                        self.request = nil
                        close()
                    }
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
            .navigationTitle(repairing == nil ? "Set up over SSH" : "Repair over SSH")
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
                            SSHQuestion(host: host, prompt: prompt, answer: respond)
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
            .sensoryFeedback(.success, trigger: result) { $1 != nil }
            .sensoryFeedback(.error, trigger: error) { $1 != nil }
            .alert(
                repairing == nil ? "Setup paused" : "Repair paused",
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
            VStack(alignment: .leading, spacing: 16) {
                Text("How do you want to fix it?").font(.largeTitle.bold())
                Label(connected?.address ?? host, systemImage: "server.rack")
                    .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    .padding(.bottom, 8)
                if server.outdated {
                    Button { confirmingUpdate = true } label: {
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
                if tools != nil {
                    Button { fix(repairing?.failure) } label: {
                        RuntimeChoice(
                            title: "Fix with Agent",
                            subtitle: "An agent on this Mac finds and fixes the problem over SSH.",
                            symbol: "wrench.and.screwdriver")
                    }
                }
            }
            .buttonStyle(.plain)
        }

        private var header: some View {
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

        private var address: some View {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text("Server address").font(.headline)
                        Spacer()
                        if !configured.isEmpty {
                            Menu("Saved SSH hosts") {
                                ForEach(configured, id: \.self) { name in
                                    Button(name) {
                                        host = name
                                        user = ""
                                        port = ""
                                        method = .automatic
                                        keyFile = nil
                                    }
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
                        GridRow {
                            Text("Runtime version")
                            TextField("Runtime version", text: $version).labelsHidden()
                        }
                    }.padding(.top, 8)
                }
                Divider()
                Label(
                    "RxCode will use the runtime on your server or install the signed preview if needed.",
                    systemImage: "arrow.down.circle"
                )
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .textFieldStyle(.roundedBorder).controlSize(.large)
        }

        private var methods: some View {
            VStack(alignment: .leading, spacing: 10) {
                option(.password, "Password", "Enter your server password when prompted.", "lock.fill")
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
                if selected && value == .key {
                    HStack {
                        Button(keyFile == nil ? "Choose File…" : "Change…") { choosingKey = true }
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

        private func close() {
            if let done { done() } else { dismiss() }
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

        private func update() {
            guard let connected else { return }
            running = true
            updating = true
            job = Task {
                defer {
                    running = false
                    updating = false
                    job = nil
                }
                do {
                    let (release, archive) = try await download(RuntimeDistribution.preview)
                    step = "Updating the runtime…"
                    try await connected.install(release, archive: archive)
                    server.version = release.version
                    step = "Checking the encrypted connection…"
                    if let machine {
                        // The service needs a moment to return to the relay.
                        for attempt in 1...4 {
                            do {
                                try await RuntimeDirectory.shared.refresh(machine)
                                break
                            } catch {
                                guard attempt < 4 else {
                                    throw RuntimeFailure(
                                        "Updated, but the relay connection still fails. An agent can look into it over SSH.")
                                }
                                try await Task.sleep(for: .seconds(2))
                            }
                        }
                    }
                    result = "The runtime is updated to \(release.version) and reachable."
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
                cat "$HOME/.local/lib/rxcode/current/VERSION" 2>/dev/null || echo none
                timeout 10 "$HOME/.local/bin/rxcode" identity 2>/dev/null || echo none
                """)
            let parts = info.split(separator: "\n").map(String.init)
            guard parts.count == 4, parts[0] == "Linux", ["x86_64", "aarch64"].contains(parts[1]) else {
                throw RuntimeFailure("Unsupported Linux system")
            }
            if parts[3].count == 64, parts[3] != target.machine.id {
                throw RuntimeFailure("This server runs a different runtime. Check the address and username.")
            }
            try Task.checkCancellation()
            server.architecture = parts[1] == "aarch64" ? "arm64" : parts[1]
            server.version =
                parts[2].range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) == nil ? nil : parts[2]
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

        private func respond(_ response: String?) {
            prompt = nil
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
                    try await server.signIn { question in
                        guard !Task.isCancelled else { return nil }
                        return await withCheckedContinuation { continuation in
                            reply = continuation
                            prompt = question
                        }
                    }
                    signedIn = true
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
                _ = try? await server.command("", exit: true)
                result =
                    directory.statuses[id]?.lingers == true
                    ? "You can now run agents on this server."
                    : "The runtime may stop when you sign out of Linux."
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

    private struct SSHQuestion: View {
        let host: String
        let prompt: SSHSignInPrompt
        let answer: (String?) -> Void
        @State private var secret = ""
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
                        Button("Trust and Continue") { answer("yes") }.buttonStyle(.borderedProminent)
                    }
                } else {
                    Text(prompt == .passphrase ? "Unlock your private key" : "Sign in to \(host)").font(
                        .title.bold())
                    if case .challenge(let challenge) = prompt {
                        Text("The server is asking for more information.").foregroundStyle(.secondary)
                        Text(verbatim: challenge)
                    }
                    SecureField(fieldLabel, text: $secret)
                        .textFieldStyle(.roundedBorder).focused($focused).frame(maxWidth: 320)
                    Text("RxCode won’t save this information.").foregroundStyle(.secondary)
                    HStack {
                        Button("Cancel", role: .cancel) { answer(nil) }
                        Button("Continue") {
                            answer(secret)
                            secret = ""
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
