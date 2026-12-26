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
    }
#endif
