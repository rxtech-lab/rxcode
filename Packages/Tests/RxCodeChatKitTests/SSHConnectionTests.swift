#if os(macOS)
    import Foundation
    import RuntimeProtocol
    import Testing
    @testable import RxCodeChatKit

    struct SSHConnectionTests {
        @Test func passwordSignInUsesInteractivePromptsOnly() throws {
            let connection = try SSHConnection(
                host: " host.example ", port: "2222", user: "ubuntu",
                method: .password, keyFile: URL(filePath: "/unused.pem"))
            let arguments = connection.authenticate
            #expect(arguments.contains("PubkeyAuthentication=no"))
            #expect(arguments.contains("PreferredAuthentications=password,keyboard-interactive"))
            #expect(arguments.contains("StrictHostKeyChecking=ask"))
            #expect(arguments.contains("BatchMode=no"))
            #expect(!arguments.contains("-i"))
            #expect(arguments.suffix(7) == ["-p", "2222", "-l", "ubuntu", "--", "host.example", "true"])
        }

        @Test func selectedPrivateKeyIsOneArgument() throws {
            let file = URL(filePath: "/example/keys with spaces/server.pem")
            let connection = try SSHConnection(
                host: "server", port: "", user: "", method: .key, keyFile: file)
            #expect(connection.authenticate.contains("IdentitiesOnly=yes"))
            #expect(connection.authenticate.contains("PreferredAuthentications=publickey"))
            #expect(connection.authenticate.suffix(5) == ["-i", file.path, "--", "server", "true"])
        }

        @Test func configuredHostKeepsItsOwnSettings() throws {
            let connection = try SSHConnection(
                host: "home", port: "", user: "", method: .automatic, keyFile: nil)
            #expect(connection.signInArguments.isEmpty)
            #expect(!connection.arguments.contains("-p"))
            #expect(!connection.arguments.contains("-l"))
            #expect(connection.authenticate.contains("ControlPath=" + connection.socket))
        }

        @Test func agentCommandOnlyUsesTheSignedInConnection() throws {
            let connection = try SSHConnection(
                host: "server", port: "2222", user: "ubuntu", method: .key,
                keyFile: URL(filePath: "/example/keys with spaces/server.pem"))
            let command = connection.agentCommand
            #expect(command.first == "/usr/bin/ssh")
            #expect(command.contains("ControlPath=" + connection.socket))
            #expect(command.contains("ProxyCommand=false"))
            #expect(command.contains("ControlMaster=no"))
            #expect(command.contains("BatchMode=yes"))
            #expect(!command.contains { $0.contains("server.pem") })
            #expect(command.suffix(6) == ["-p", "2222", "-l", "ubuntu", "--", "server"])
            // The agent receives this as one line, so no argument may need quoting.
            #expect(command.allSatisfy { !$0.contains(" ") })
            #expect(connection.address == "ubuntu@server:2222")
        }

        @MainActor @Test func updateRequiresTheCurrentPreview() {
            #expect(RuntimeSSHSetup.ServerInfo(version: nil).outdated)
            #expect(RuntimeSSHSetup.ServerInfo(version: "0.1.0").outdated)
            #expect(!RuntimeSSHSetup.ServerInfo(version: RuntimeDistribution.preview).outdated)
            #expect(!RuntimeSSHSetup.ServerInfo(version: "10.0.0").outdated)
            #expect(RuntimeSSHSetup.ServerInfo(version: "10.0.0-local.1234").outdated)
        }

        @Test func missingToolsNeedACompleteAnswer() throws {
            #expect(try ServerTool.missing(in: "node\ngo\nchecked") == [.python, .bun, .docker])
            #expect(try ServerTool.missing(in: "node\npython\ngo\nbun\ndocker\nchecked").isEmpty)
            #expect(try ServerTool.missing(in: "checked") == ServerTool.allCases)
            #expect(throws: (any Error).self) { try ServerTool.missing(in: "node\npython") }
            #expect(throws: (any Error).self) { try ServerTool.missing(in: "") }
        }

        @Test func invalidConnectionDetails() {
            for (host, port) in [
                ("-option", ""), ("user@server", ""), ("server", "65536"), ("server", "0"),
            ] {
                #expect(throws: (any Error).self) {
                    try SSHConnection(host: host, port: port, user: "", method: .password, keyFile: nil)
                }
            }
            for file in [nil, URL(filePath: "/example/key.pub")] {
                #expect(throws: (any Error).self) {
                    try SSHConnection(host: "server", port: "", user: "", method: .key, keyFile: file)
                }
            }
        }

        @Test func helperPassesOneAnswerThroughPipes() throws {
            let process = Process()
            let helper: URL = try #require(SSHConnection.askPassHelper)
            process.executableURL = helper
            process.environment = ["RXCODE_PROMPT_ID": "fixture"]
            let question = "Password: "
            process.arguments = [question]
            let input = Pipe()
            let output = Pipe()
            let diagnostics = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = diagnostics
            try process.run()
            let reply = "  sample $& ' \n"
            try input.fileHandleForWriting.write(contentsOf: Data((reply + "ignored\n").utf8))
            try input.fileHandleForWriting.close()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
            let marker = "\nfixture:" + Data(question.utf8).base64EncodedString() + "\n"
            #expect(try diagnostics.fileHandleForReading.readToEnd() == Data(marker.utf8))
            #expect(try output.fileHandleForReading.readToEnd() == Data(reply.utf8))
        }

        @Test func promptsSeparateHostTrustFromSecrets() throws {
            let trust =
                "The authenticity of host 'server' can't be established.\nED25519 key fingerprint is: SHA256:example\nAre you sure you want to continue connecting (yes/no/[fingerprint])? "
            #expect(try SSHSignInPrompt(trust, method: .password) == .fingerprint("SHA256:example"))
            #expect(try SSHSignInPrompt("ubuntu@host's password: ", method: .password) == .password)
            #expect(try SSHSignInPrompt("Enter passphrase for key '/key': ", method: .key) == .passphrase)
            #expect(throws: (any Error).self) { try SSHSignInPrompt("unknown yes/no", method: .password) }
        }

        @Test func passwordAccountNormalizesHostPortAndUser() throws {
            let implicitPort = try SSHConnection(
                host: " Server.Example.COM ", port: "", user: "ubuntu", method: .password, keyFile: nil)
            let explicitPort = try SSHConnection(
                host: "server.example.com", port: "22", user: "ubuntu", method: .password, keyFile: nil)
            #expect(implicitPort.passwordAccount == "ubuntu@server.example.com:22")
            #expect(implicitPort.passwordAccount == explicitPort.passwordAccount)

            let custom = try SSHConnection(
                host: "192.0.2.10", port: "2222", user: "", method: .password, keyFile: nil)
            #expect(custom.passwordAccount == "@192.0.2.10:2222")
            #expect(SSHConnection.passwordAccount(host: "   ", port: nil, user: "ubuntu") == nil)

            let machine = ExecutionMachine(
                id: "m1", direct: nil, relay: nil, name: "dev",
                sshHost: "Server.Example.COM", sshPort: nil, sshUser: "ubuntu")
            #expect(machine.sshPasswordAccount == implicitPort.passwordAccount)
        }

        @Test func terminalArgumentsReuseSignedInControlMaster() throws {
            let connection = try SSHConnection(
                host: "server.example", port: "2222", user: "ubuntu", method: .password, keyFile: nil)
            let args = connection.terminalArguments
            #expect(args.contains("StrictHostKeyChecking=yes"))
            #expect(args.contains("ControlMaster=no"))
            #expect(args.contains("ControlPath=" + connection.socket))
            #expect(args.contains("ForwardAgent=no"))
            #expect(args.contains("ClearAllForwardings=yes"))
            #expect(args.suffix(6) == ["-p", "2222", "-l", "ubuntu", "--", "server.example"])
        }

        @MainActor @Test func authenticatorSavesPasswordOnlyAfterSuccess() async throws {
            let store = InMemorySSHPasswordStore()
            let connection = try SSHConnection(
                host: "server.example", port: "", user: "ubuntu", method: .password, keyFile: nil)

            // Failed sign-in must not store a wrong password.
            await #expect(throws: SSHAuthenticationRejectedError.self) {
                try await SSHPasswordAuthenticator.signIn(
                    connection,
                    store: store,
                    prompt: { _, _ in SSHPromptReply("wrong-pass", saveInKeychain: true) },
                    runSignIn: { answer in
                        let reply = await answer(.password)
                        #expect(reply == "wrong-pass")
                        throw SSHAuthenticationRejectedError(message: "Permission denied")
                    }
                )
            }
            #expect(!store.hasPassword(for: connection.passwordAccount))

            // Declining to save keeps Keychain empty even when sign-in succeeds.
            try await SSHPasswordAuthenticator.signIn(
                connection,
                store: store,
                prompt: { _, _ in SSHPromptReply("good-pass", saveInKeychain: false) },
                runSignIn: { answer in
                    #expect(await answer(.password) == "good-pass")
                }
            )
            #expect(!store.hasPassword(for: connection.passwordAccount))

            // Opting in saves after authentication succeeds.
            try await SSHPasswordAuthenticator.signIn(
                connection,
                store: store,
                prompt: { _, _ in SSHPromptReply("good-pass", saveInKeychain: true) },
                runSignIn: { answer in
                    #expect(await answer(.password) == "good-pass")
                }
            )
            #expect(store.hasPassword(for: connection.passwordAccount))
            #expect(store.storedValue(for: connection.passwordAccount) == "good-pass")
        }

        @MainActor @Test func authenticatorUnlocksSavedPasswordWithTouchIDWithoutTyping() async throws {
            let store = InMemorySSHPasswordStore(canUseTouchID: true)
            let connection = try SSHConnection(
                host: "server.example", port: "", user: "ubuntu", method: .password, keyFile: nil)
            try store.save("saved-secret", for: connection.passwordAccount)

            var promptedCount = 0
            var unlockedNoticeCount = 0
            try await SSHPasswordAuthenticator.signIn(
                connection,
                store: store,
                onUnlocking: { unlockedNoticeCount += 1 },
                prompt: { question, _ in
                    promptedCount += 1
                    if case .fingerprint = question { return SSHPromptReply("yes") }
                    return nil
                },
                runSignIn: { answer in
                    #expect(await answer(.fingerprint("SHA256:abc")) == "yes")
                    #expect(await answer(.password) == "saved-secret")
                }
            )
            #expect(promptedCount == 1) // Only fingerprint was prompted; password came from Keychain.
            #expect(unlockedNoticeCount == 1)
            #expect(store.lastReason?.contains("ubuntu@server.example") == true)
        }

        @MainActor @Test func authenticatorFallsBackWhenTouchIDCancelled() async throws {
            let store = InMemorySSHPasswordStore(canUseTouchID: true)
            let connection = try SSHConnection(
                host: "server.example", port: "", user: "ubuntu", method: .password, keyFile: nil)
            try store.save("saved-secret", for: connection.passwordAccount)
            store.nextLoadError = .authenticationCancelled

            var receivedNote: String?
            try await SSHPasswordAuthenticator.signIn(
                connection,
                store: store,
                prompt: { _, note in
                    receivedNote = note
                    return SSHPromptReply("typed-secret", saveInKeychain: false)
                },
                runSignIn: { answer in
                    #expect(await answer(.password) == "typed-secret")
                }
            )
            #expect(receivedNote?.contains("Touch ID") == true)
        }

        @MainActor @Test func authenticatorRetriesAndUpdatesWhenSavedPasswordRejected() async throws {
            let store = InMemorySSHPasswordStore(canUseTouchID: true)
            let connection = try SSHConnection(
                host: "server.example", port: "", user: "ubuntu", method: .password, keyFile: nil)
            try store.save("stale-secret", for: connection.passwordAccount)

            let attempts = Counter()
            var receivedNote: String?
            try await SSHPasswordAuthenticator.signIn(
                connection,
                store: store,
                prompt: { _, note in
                    receivedNote = note
                    return SSHPromptReply("fresh-secret", saveInKeychain: true)
                },
                runSignIn: { answer in
                    attempts.increment()
                    let provided = await answer(.password)
                    if provided == "stale-secret" {
                        throw SSHAuthenticationRejectedError(message: "Permission denied")
                    }
                    #expect(provided == "fresh-secret")
                }
            )
            #expect(attempts.value == 2)
            #expect(receivedNote?.contains("saved password") == true)
            #expect(store.storedValue(for: connection.passwordAccount) == "fresh-secret")
        }
    }

    private final class Counter: @unchecked Sendable {
        private(set) var value = 0
        func increment() { value += 1 }
    }

    private final class InMemorySSHPasswordStore: SSHPasswordStoring, @unchecked Sendable {
        let canUseTouchID: Bool
        private var storage: [String: String] = [:]
        var nextLoadError: SSHPasswordError?
        var lastReason: String?

        init(canUseTouchID: Bool = true) {
            self.canUseTouchID = canUseTouchID
        }

        func hasPassword(for account: String) -> Bool {
            storage[account] != nil
        }

        func save(_ password: String, for account: String) throws {
            storage[account] = password
        }

        func load(for account: String, reason: String) async throws -> String? {
            lastReason = reason
            if let error = nextLoadError {
                nextLoadError = nil
                throw error
            }
            return storage[account]
        }

        func delete(for account: String) {
            storage.removeValue(forKey: account)
        }

        func storedValue(for account: String) -> String? {
            storage[account]
        }
    }
#endif
