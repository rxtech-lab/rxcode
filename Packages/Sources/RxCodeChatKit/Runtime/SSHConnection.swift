#if os(macOS)
    import Foundation
    import RuntimeProtocol

    nonisolated enum SSHSignIn: Sendable, Hashable {
        case password, key, automatic
    }

    nonisolated enum SSHInstallProgress: Sendable, Equatable {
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
        func command(
            _ operation: String, input: Data? = nil, exit: Bool = false,
            progress: @escaping @Sendable (SSHInstallProgress) -> Void = { _ in }
        ) async throws -> String {
            try await Task.detached {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                let strict = [
                    "-o", "StrictHostKeyChecking=yes", "-o", "BatchMode=yes", "-o", "ControlMaster=no",
                ]
                // Never reconnect with other credentials to upload an executable.
                process.arguments = strict + (input == nil ? [] : ["-o", "ProxyCommand=false"])
                    + arguments + (exit ? ["-O", "exit", "--", host] : ["--", host, operation])
                let pipe = Pipe()
                let upload = Pipe()
                // The server may close its end while the archive is still being written.
                if input != nil, fcntl(upload.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != 0 {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                process.standardInput = upload
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice
                try process.run()
                // Never interpret remote text as a command or display it as setup guidance.
                if let input {
                    DispatchQueue.global().async {
                        try? Self.writeArchive(input, to: upload.fileHandleForWriting, progress: progress)
                        try? upload.fileHandleForWriting.close()
                    }
                } else {
                    try upload.fileHandleForWriting.close()
                }
                var output = Data()
                var reader = SSHInstallProgressReader()
                while let chunk = try pipe.fileHandleForReading.read(upToCount: 4096), !chunk.isEmpty {
                    guard output.count + chunk.count < 16_384 else {
                        process.terminate()
                        throw RuntimeFailure("Unexpected SSH response")
                    }
                    output.append(chunk)
                    if input != nil { reader.read(output, progress: progress) }
                }
                process.waitUntilExit()
                guard process.terminationStatus == 0 else {
                    throw SSHCommandFailure(status: process.terminationStatus)
                }
                return String(decoding: output, as: UTF8.self).trimmingCharacters(
                    in: .whitespacesAndNewlines)
            }.value
        }

        static func writeArchive(_ data: Data, to handle: FileHandle, progress: (SSHInstallProgress) -> Void) throws {
            progress(.uploading(sent: 0, total: data.count))
            var start = data.startIndex
            while start < data.endIndex {
                let end = min(start + 512 * 1024, data.endIndex)
                try handle.write(contentsOf: data[start..<end])
                progress(.uploading(sent: end - data.startIndex, total: data.count))
                start = end
            }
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
                if [ -n "$paused" ]; then "$cli" resume >/dev/null 2>&1 || true; fi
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
            cat > runtime.tar.gz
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
                "$cli" pause >/dev/null 2>&1 || exit 75
                paused=1
            elif [ -n "$local_version" ]; then
                exit 80
            fi
            echo rxcode:installing || true
            if ! ./rxcode install >/dev/null; then
                [ "$(readlink "$base/current" 2>/dev/null || true)" != "$old" ] || exit 1
            elif "$cli" restart >/dev/null && ready; then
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
