#if os(macOS)
    import Foundation
    import RuntimeProtocol

    nonisolated struct SSHAuthenticationRejectedError: LocalizedError, Sendable {
        let message: String
        var errorDescription: String? { message }
    }

    nonisolated enum SSHSignInPrompt: Hashable, Sendable {
        case fingerprint(String)
        case password
        case passphrase
        case challenge(String)

        init(_ prompt: String, method: SSHSignIn) throws {
            if prompt.hasPrefix("The authenticity of host "),
                let line = prompt.split(separator: "\n").first(where: { $0.contains(" key fingerprint is") }),
                let hash = line.split(separator: " ").last, hash.hasPrefix("SHA256:")
            {
                self = .fingerprint(String(hash).trimmingCharacters(in: CharacterSet(charactersIn: ".")))
            } else if method == .key && prompt.hasPrefix("Enter passphrase for key ") {
                self = .passphrase
            } else if method == .password
                && prompt.lowercased().trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(
                    "password:")
            {
                self = .password
            } else if method == .password && !prompt.isEmpty && !prompt.contains("yes/no") {
                self = .challenge(String(prompt.prefix(240)))
            } else {
                throw RuntimeFailure("Use SSH settings to answer this server’s sign-in prompts.")
            }
        }
    }

    extension SSHConnection {
        nonisolated static var askPassHelper: URL? {
            Bundle.module.url(forResource: "RuntimeAskPass", withExtension: nil)
        }

        // OpenSSH's askpass child inherits stdin. Only answer requests marked by our
        // helper, never arbitrary text in server banners or diagnostics.
        @concurrent
        func signIn(answer: @MainActor @Sendable (SSHSignInPrompt) async -> String?) async throws {
            guard let helper = Self.askPassHelper,
                FileManager.default.isExecutableFile(atPath: helper.path)
            else {
                throw RuntimeFailure(
                    "The sign-in helper is missing. Choose SSH settings to connect in a terminal.")
            }
            if let keyFile {
                let values = try keyFile.resourceValues(forKeys: [.isRegularFileKey, .isReadableKey])
                guard values.isRegularFile == true, values.isReadable == true else {
                    throw RuntimeFailure("Choose a private key file you can open on this Mac.")
                }
            }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments =
                ["-o", "NumberOfPasswordPrompts=1", "-o", "FingerprintHash=sha256"] + authenticate
            let token = UUID().uuidString
            var environment = ProcessInfo.processInfo.environment
            environment["SSH_ASKPASS"] = helper.path
            environment["SSH_ASKPASS_REQUIRE"] = "force"
            environment["RXCODE_PROMPT_ID"] = token
            process.environment = environment
            let input = Pipe()
            let diagnostics = Pipe()
            process.standardInput = input
            process.standardError = diagnostics
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            defer {
                try? input.fileHandleForWriting.close()
                if process.isRunning { process.terminate() }
            }
            try await withTaskCancellationHandler {
                var failure =
                    method == .key
                    ? "Check the server address, username and private key, then try again."
                    : "Check the server address, username and password, then try again."
                var authenticationRejected = false
                for try await line in diagnostics.fileHandleForReading.bytes.lines {
                    try Task.checkCancellation()
                    if line.contains("Host key verification failed") {
                        authenticationRejected = false
                        failure =
                            "The server’s identity could not be verified. Check its fingerprint with the server owner."
                    } else if line.contains("UNPROTECTED PRIVATE KEY FILE") {
                        authenticationRejected = false
                        failure =
                            "Only you should be able to read the key. Restrict access in Finder’s Get Info window."
                    } else if line.contains("Connection refused") || line.contains("Connection timed out")
                        || line.contains("Could not resolve hostname")
                    {
                        authenticationRejected = false
                        failure = "Couldn’t reach the server. Check the address, port and network connection."
                    } else if line.contains("Permission denied") || line.contains("Authentication failed") {
                        authenticationRejected = true
                    }
                    guard line.hasPrefix(token + ":"),
                        let data = Data(base64Encoded: String(line.dropFirst(token.count + 1)))
                    else { continue }
                    let prompt = try SSHSignInPrompt(String(decoding: data, as: UTF8.self), method: method)
                    guard let response = await answer(prompt) else { throw CancellationError() }
                    try Task.checkCancellation()
                    guard !response.contains(where: { $0.isNewline || $0 == "\0" }) else {
                        throw RuntimeFailure("Enter a single line to sign in.")
                    }
                    try input.fileHandleForWriting.write(contentsOf: Data((response + "\n").utf8))
                }
                process.waitUntilExit()
                try Task.checkCancellation()
                guard process.terminationStatus == 0 else {
                    if authenticationRejected {
                        throw SSHAuthenticationRejectedError(message: failure)
                    }
                    throw RuntimeFailure(failure)
                }
            } onCancel: {
                if process.isRunning { process.terminate() }
            }
        }
    }
#endif
