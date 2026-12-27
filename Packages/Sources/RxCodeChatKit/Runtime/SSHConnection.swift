#if os(macOS)
    import Foundation
    import RuntimeProtocol

    nonisolated enum SSHSignIn: Sendable, Hashable {
        case password, key, automatic
    }

    /// Keeps the exit status, so a script can tell the app why it stopped.
    nonisolated struct SSHCommandFailure: LocalizedError {
        let status: Int32
        var errorDescription: String? {
            "SSH operation failed. Check the host key, authentication and user service."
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
                "ControlPersist=1800", "-o", "ServerAliveInterval=30",
            ]
                + arguments + ["--", host, "true"]
        }
        func command(_ operation: String, input: Data? = nil, exit: Bool = false) async throws -> String {
            try await Task.detached {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                let strict = [
                    "-o", "StrictHostKeyChecking=yes", "-o", "BatchMode=yes", "-o", "ControlMaster=no",
                ]
                process.arguments =
                    strict + arguments + (exit ? ["-O", "exit", "--", host] : ["--", host, operation])
                let pipe = Pipe()
                let upload = Pipe()
                process.standardInput = upload
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice
                try process.run()
                // Never interpret remote text as a command or display it as setup guidance.
                if let input {
                    DispatchQueue.global().async {
                        try? upload.fileHandleForWriting.write(contentsOf: input)
                        try? upload.fileHandleForWriting.close()
                    }
                } else {
                    try upload.fileHandleForWriting.close()
                }
                var output = Data()
                while let chunk = try pipe.fileHandleForReading.read(upToCount: 4096), !chunk.isEmpty {
                    guard output.count + chunk.count < 16_384 else {
                        process.terminate()
                        throw RuntimeFailure("Unexpected SSH response")
                    }
                    output.append(chunk)
                }
                process.waitUntilExit()
                guard process.terminationStatus == 0 else {
                    throw SSHCommandFailure(status: process.terminationStatus)
                }
                return String(decoding: output, as: UTF8.self).trimmingCharacters(
                    in: .whitespacesAndNewlines)
            }.value
        }

        /// Installs or updates the runtime. Running agents block an update, and a
        /// version that doesn't start is replaced by the previous one.
        func install(_ distribution: RuntimeDistribution, archive: Data) async throws {
            try distribution.artifact.validate(archive)
            do { _ = try await command(Self.installScript(digest: archive.runtimeDigest), input: archive) } catch
                let error as SSHCommandFailure
            {
                switch error.status {
                case 75:
                    throw RuntimeFailure(
                        "The runtime is busy. Wait for running agents, installations and pairing to finish, then try again.")
                case 76:
                    throw RuntimeFailure("The new version didn't start, so the previous version was restored.")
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

        static func installScript(digest: String) -> String {
            """
            set -eu
            umask 077
            cli="$HOME/.local/bin/rxcode"
            base="$HOME/.local/lib/rxcode"
            # Some servers don't allow programs to run from /tmp.
            dir=$(mktemp -d "$HOME/.rxcode-install.XXXXXX")
            paused=
            finish() {
                if [ -n "$paused" ]; then "$cli" resume >/dev/null 2>&1 || true; fi
                rm -rf "$dir"
            }
            trap finish EXIT
            ready() {
                for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
                    if timeout 5 "$cli" identity >/dev/null 2>&1; then return 0; fi
                    sleep 1
                done
                return 1
            }
            cd "$dir"
            cat > runtime.tar.gz
            printf '%s  runtime.tar.gz\\n' '\(digest)' | sha256sum -c - >/dev/null
            tar -xzf runtime.tar.gz
            old=$(readlink "$base/current" 2>/dev/null || true)
            if [ -n "$old" ] && timeout 10 "$cli" identity >/dev/null 2>&1; then
                "$cli" pause >/dev/null 2>&1 || exit 75
                paused=1
            fi
            ./rxcode install >/dev/null
            if "$cli" restart >/dev/null && ready; then
                paused=
                exit 0
            fi
            if [ -n "$old" ]; then
                ln -sfn "$old" "$base/current"
                "$cli" restart >/dev/null || true
                exit 76
            fi
            exit 1
            """
        }
    }

#endif
