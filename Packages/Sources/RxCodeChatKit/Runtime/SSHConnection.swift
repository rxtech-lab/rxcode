#if os(macOS)
    import Foundation
    import RuntimeProtocol

    nonisolated enum SSHSignIn: Sendable, Hashable {
        case password, key, automatic
    }

    nonisolated enum SSHInstallProgress: Sendable, Hashable {
        case uploading(sent: Int, total: Int)
        case unpacking, installing, starting
    }

    /// Read only complete, expected markers from the bounded SSH output buffer.
    nonisolated struct SSHInstallProgressReader {
        private static let markers: [(String, SSHInstallProgress)] = [
            ("rxcode:unpacking", .unpacking),
            ("rxcode:installing", .installing),
            ("rxcode:starting", .starting),
        ]
        private var offset = 0
        private var next = 0

        mutating func read(_ output: Data, progress: (SSHInstallProgress) -> Void) {
            while next < Self.markers.count, let end = output[offset...].firstIndex(of: 10) {
                let (marker, phase) = Self.markers[next]
                if output[offset..<end].elementsEqual(marker.utf8) {
                    next += 1
                    progress(phase)
                }
                offset = end + 1
            }
        }
    }

    nonisolated struct SSHConnection: Sendable, Identifiable {
        let host: String
        let port: Int
        let user: String
        let setup = UUID()
        var id: UUID { setup }
        let method: SSHSignIn
        let keyFile: URL?

        static func safe(_ name: String) -> Bool {
            !name.isEmpty && name.first != "-" && name.utf8.count < 254
                && name.utf8.allSatisfy {
                    (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                        || [45, 46, 95, 58].contains($0)
                }
        }

        init(host: String, port: String, user: String, method: SSHSignIn, keyFile: URL?) throws {
            let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
            let user = user.trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.safe(host) else {
                throw RuntimeFailure("Enter the server address without ssh or a username.")
            }
            guard user.isEmpty || Self.safe(user) else {
                throw RuntimeFailure("Check the username for this server.")
            }
            guard let number = Int(port.isEmpty ? "0" : port),
                port.isEmpty || (1...65535).contains(number)
            else { throw RuntimeFailure("Use a port from 1 to 65535, or leave it blank.") }
            if method == .key {
                guard let keyFile, keyFile.isFileURL, keyFile.pathExtension.lowercased() != "pub" else {
                    throw RuntimeFailure(
                        "Choose the private key file. A public key (.pub) cannot sign you in.")
                }
            }
            self.host = host
            self.port = number
            self.user = user
            self.method = method
            self.keyFile = method == .key ? keyFile : nil
        }

        var signInArguments: [String] {
            switch method {
            case .automatic: return []
            case .password:
                return [
                    "-o", "PreferredAuthentications=password,keyboard-interactive",
                    "-o", "PasswordAuthentication=yes", "-o", "KbdInteractiveAuthentication=yes",
                    "-o", "PubkeyAuthentication=no",
                ]
            case .key:
                guard let keyFile else { return [] }
                return [
                    "-o", "PreferredAuthentications=publickey", "-o", "PubkeyAuthentication=yes",
                    "-o", "IdentitiesOnly=yes", "-i", keyFile.path,
                ]
            }
        }

        var socket: String { "~/.ssh/rxcode-\(setup.uuidString)" }
        var arguments: [String] {
            [
                "-o", "ControlPath=\(socket)", "-o", "ConnectTimeout=12", "-o", "ForwardAgent=no",
                "-o", "ClearAllForwardings=yes",
            ] + signInArguments + (port > 0 ? ["-p", String(port)] : [])
                + (user.isEmpty ? [] : ["-l", user])
        }
        var address: String {
            (user.isEmpty ? "" : user + "@") + host + (port > 0 ? ":\(port)" : "")
        }
        /// Canonical Keychain account identifier for this SSH destination.
        static func passwordAccount(host: String, port: Int?, user: String?) -> String? {
            let normalizedHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !normalizedHost.isEmpty else { return nil }
            let normalizedUser = (user ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let effectivePort = (port ?? 0) > 0 ? port! : 22
            return "\(normalizedUser)@\(normalizedHost):\(effectivePort)"
        }
        var passwordAccount: String {
            Self.passwordAccount(host: host, port: port, user: user)
                ?? "\(user)@\(host.lowercased()):\(port > 0 ? port : 22)"
        }
        /// Arguments for opening an interactive terminal over this signed-in ControlMaster.
        var terminalArguments: [String] {
            [
                "-o", "StrictHostKeyChecking=yes", "-o", "ControlMaster=no",
                "-o", "ControlPath=\(socket)", "-o", "ForwardAgent=no",
                "-o", "ClearAllForwardings=yes",
            ] + (port > 0 ? ["-p", String(port)] : []) + (user.isEmpty ? [] : ["-l", user]) + ["--", host]
        }
        /// Lets a local agent run commands over this signed-in connection. Once it
        /// closes, the disabled proxy stops SSH from connecting with other credentials.
        var agentCommand: [String] {
            [
                "/usr/bin/ssh", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "ControlMaster=no",
                "-o", "ControlPath=\(socket)", "-o", "ProxyCommand=false", "-o", "ForwardAgent=no",
                "-o", "ClearAllForwardings=yes",
            ] + (port > 0 ? ["-p", String(port)] : []) + (user.isEmpty ? [] : ["-l", user]) + ["--", host]
        }
        // An agent can think for minutes between commands. The app closes the
        // connection itself, so the timeout only covers an unexpected exit.
        var authenticate: [String] {
            [
                "-o", "BatchMode=no", "-o", "StrictHostKeyChecking=ask", "-o", "ControlMaster=yes", "-o",
                "ControlPersist=1800", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
            ]
                + arguments + ["--", host, "true"]
        }
        func command(
            _ operation: String, input: Data? = nil, exit: Bool = false,
            idleTimeout: TimeInterval? = nil,
            progress: @escaping @Sendable (SSHInstallProgress) -> Void = { _ in }
        ) async throws -> String {
            let strict = [
                "-o", "StrictHostKeyChecking=yes", "-o", "BatchMode=yes", "-o", "ControlMaster=no",
            ]
            // Never reconnect with other credentials to upload an executable.
            let commandArguments = strict + (input == nil ? [] : ["-o", "ProxyCommand=false"])
                + arguments + (exit ? ["-O", "exit", "--", host] : ["--", host, operation])
            let timeout = idleTimeout ?? (exit ? 10 : input == nil ? 60 : 120)
            return try await Self.runProcess(
                executable: URL(fileURLWithPath: "/usr/bin/ssh"),
                arguments: commandArguments,
                input: input,
                idleTimeout: timeout,
                progress: progress
            )
        }

        /// Installs or updates the runtime. Running agents block an update, and a
        /// version that doesn't start is replaced by the previous one.
        func install(
            _ distribution: RuntimeDistribution, archive: Data,
            progress: @escaping @Sendable (SSHInstallProgress) -> Void = { _ in }
        ) async throws {
            try distribution.artifact.validate(archive)
            try await upload(archive, script: Self.installScript(digest: distribution.artifact.sha256), progress: progress)
        }

        /// Only an explicitly selected test build can take this path. A local version
        /// must never occupy a signed release's directory on the server.
        func installLocal(
            _ archive: LocalRuntimeArchive, architecture: String, identity: String,
            progress: @escaping @Sendable (SSHInstallProgress) -> Void = { _ in }
        ) async throws {
            try archive.validate(for: architecture)
            guard identity.utf8.count == 64, identity.allSatisfy(\.isHexDigit) else {
                throw RuntimeFailure("Unexpected runtime identity")
            }
            let script = Self.installScript(digest: archive.digest, localVersion: archive.version, identity: identity)
            try await upload(archive.data, script: script, progress: progress)
        }

        private func upload(
            _ archive: Data, script: String, progress: @escaping @Sendable (SSHInstallProgress) -> Void
        ) async throws {
            try Task.checkCancellation()
            do {
                _ = try await command(script, input: archive, progress: progress)
            } catch let error as SSHCommandFailure {
                switch error.status {
                case 75:
                    throw RuntimeFailure(
                        "The runtime is busy. Wait for running agents, installations and pairing to finish, then try again.")
                case 76:
                    throw RuntimeFailure("The new version didn't start, so the previous version was restored.")
                case 77:
                    throw RuntimeFailure("This version already exists with different files. Build again with a new version.")
                case 78:
                    throw RuntimeFailure("This server runs a different runtime. Check the address and username.")
                case 79:
                    throw RuntimeFailure("The uploaded runtime failed verification. Choose the archive again and retry.")
                case 80:
                    throw RuntimeFailure("Start or repair the paired runtime before deploying a local build.")
                case 81:
                    throw RuntimeFailure(
                        "Couldn’t save the uploaded runtime on the server. Check available disk space and try again.")
                case 82:
                    throw RuntimeFailure(
                        "Installing the runtime on the server failed or timed out. Check the user service and try again.")
                default: throw error
                }
            }
        }

        /// Without lingering, systemd stops the runtime seconds after the last logout
        /// and doesn't start it at boot. Returns whether it is on.
        func enableLingering() async -> Bool {
            (try? await command(Self.lingerScript)) == "on"
        }

        /// Most systems let users change this for themselves. Otherwise it needs
        /// sudo, which is only used when it doesn't ask for a password.
        static let lingerScript = """
            user=$(id -un)
            on() { test -e "/var/lib/systemd/linger/$user"; }
            on || timeout 10 loginctl --no-ask-password enable-linger </dev/null >/dev/null 2>&1 || true
            on || timeout 10 sudo -n loginctl enable-linger "$user" </dev/null >/dev/null 2>&1 || true
            if on; then echo on; else echo off; fi
            """

        static func installScript(digest: String, localVersion: String = "", identity: String = "") -> String {
            """
            set -eu
            umask 077
            cli="$HOME/.local/bin/rxcode"
            base="$HOME/.local/lib/rxcode"
            local_version='\(localVersion)'
            expected_id='\(identity)'
            # Some servers don't allow programs to run from /tmp.
            dir=$(mktemp -d "$HOME/.rxcode-install.XXXXXX")
            paused=
            finish() {
                if [ -n "$paused" ]; then timeout 10 "$cli" resume >/dev/null 2>&1 || true; fi
                rm -rf "$dir"
            }
            trap finish EXIT
            ready() {
                echo rxcode:starting || true
                for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
                    if id=$(timeout 5 "$cli" identity 2>/dev/null); then
                        [ -n "$local_version" ] || return 0
                        [ "$id" = "$expected_id" ] && timeout 5 "$cli" status 2>/dev/null |
                            grep -Fq '"version":"'"$local_version"'"' && return 0
                    fi
                    sleep 1
                done
                return 1
            }
            cd "$dir"
            cat > runtime.tar.gz || exit 81
            echo rxcode:unpacking || true
            printf '%s  runtime.tar.gz\\n' '\(digest)' | sha256sum -c - >/dev/null || exit 79
            tar -xzf runtime.tar.gz -- VERSION rxcode rxcode-service || exit 79
            if [ -n "$local_version" ]; then
                [ "$(cat VERSION)" = "$local_version" ] || exit 79
                # The Linux installer reuses a version directory if it already exists.
                if [ -d "$base/releases/$local_version" ]; then
                    for file in VERSION rxcode rxcode-service; do
                        cmp -s "$file" "$base/releases/$local_version/$file" || exit 77
                    done
                fi
            fi
            old=$(readlink "$base/current" 2>/dev/null || true)
            if [ -n "$old" ] && id=$(timeout 10 "$cli" identity 2>/dev/null); then
                [ -z "$expected_id" ] || [ "$id" = "$expected_id" ] || exit 78
                timeout 15 "$cli" pause >/dev/null 2>&1 || exit 75
                paused=1
            elif [ -n "$local_version" ]; then
                exit 80
            fi
            echo rxcode:installing || true
            if ! timeout 90 ./rxcode install >/dev/null; then
                [ "$(readlink "$base/current" 2>/dev/null || true)" != "$old" ] || exit 82
            elif timeout 90 "$cli" restart >/dev/null && ready; then
                paused=
                exit 0
            fi
            if [ -n "$old" ]; then
                ln -sfn "$old" "$base/current"
                timeout 60 "$cli" restart >/dev/null || true
                exit 76
            fi
            exit 1
            """
        }
    }

#endif
