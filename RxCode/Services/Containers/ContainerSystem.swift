import Foundation

nonisolated struct ContainerRegistryDenied: LocalizedError {
    var errorDescription: String? { "Registry access denied. Check your sign-in and repository permissions." }
}

nonisolated struct ContainerSystemStatus: Decodable, Sendable {
    struct Version: Decodable { let version: String }
    struct Host: Decodable {
        let architecture: String
        let cpus: Int
        let operatingSystem: String
    }
    let client, server: Version?
    let host: Host?
    let status: String
    var running: Bool { status == "running" }
}

nonisolated struct ContainerSystem: Sendable {
    static let updater = "/usr/local/bin/update-container.sh"
    let runtime: any ContainerRuntime

    init(runtime: any ContainerRuntime = AppleContainerRuntime()) {
        self.runtime = runtime
    }

    func status() async -> ContainerSystemStatus? {
        if let data = try? await runtime.execute(["system", "status", "--format", "json"]),
           let status = try? JSONDecoder().decode(ContainerSystemStatus.self, from: data) {
            return status
        }
        guard let data = try? await runtime.execute(["--version"]),
              let version = String(decoding: data, as: UTF8.self).split(separator: " ").dropFirst(3).first else { return nil }
        return .init(client: .init(version: String(version)), server: nil, host: nil, status: "unavailable")
    }

    func registryLogins() async -> Set<RegistryEndpoint>? {
        guard let data = try? await runtime.execute(["registry", "list", "--quiet"]) else { return nil }
        return Set(String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap {
            let host = $0.trimmingCharacters(in: .whitespaces)
            return host == "registry-1.docker.io" ? .docker : RegistryEndpoint(host)
        })
    }

    static func loginArguments(for registry: RegistryEndpoint, username: String) throws -> [String] {
        guard !username.isEmpty, !username.hasPrefix("-"), !username.contains(":"),
              username.rangeOfCharacter(from: .controlCharacters.union(.whitespacesAndNewlines)) == nil else {
            throw ContainerServiceError("Enter a valid registry username.")
        }
        return ["registry", "login", "--username", username, "--password-stdin", registry.host]
    }

    func login(to registry: RegistryEndpoint, username: String, token: String) async throws {
        let args = try Self.loginArguments(for: registry, username: username)
        guard !token.isEmpty, token.utf8.count <= 16384, token.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw ContainerServiceError("Enter a valid single-line registry credential.")
        }
        _ = try await runtime.execute(args, input: Data((token + "\n").utf8))
    }

    func logout(from registry: RegistryEndpoint) async throws {
        _ = try await runtime.execute(["registry", "logout", registry.host])
    }

    func stop() async throws {
        _ = try await runtime.execute(["system", "stop"])
    }

    func start(restart: Bool) async throws {
        if restart { try await stop() }
        _ = try await runtime.execute(["system", "start", "--disable-kernel-install"])
    }
}
