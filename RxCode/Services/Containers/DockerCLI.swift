import Foundation

/// The Docker CLI has its own contexts and IDs. Only request the inventory
/// fields that are safe to return to the agent, even from a remote daemon.
nonisolated struct DockerCLI: Sendable {
    typealias Run = @Sendable ([String]) async throws -> String
    private let run: Run

    init(run: @escaping Run = { try await DockerCLI.execute($0) }) {
        self.run = run
    }

    struct Container: Decodable, Equatable, Sendable {
        let id, name, state, image, ports: String
    }

    struct Image: Decodable, Sendable {
        let id, repository, tag, digest: String
    }

    struct Volume: Decodable, Sendable {
        let name, driver: String
    }

    struct Stats: Decodable, Sendable {
        let id, cpu, memory, network, disk: String
    }

    enum Action: String, Sendable {
        case start, stop, restart, delete, pull
    }

    struct Change: Sendable, Equatable {
        let context: String
        fileprivate let daemonID: String
        let action: Action
        let target: String
        let container: Container?
    }

    func contexts() async throws -> (current: String, names: [String]) {
        let current = try await run(["context", "show"]).trimmingCharacters(in: .newlines)
        let names = try await run(["context", "ls", "--quiet"]).split(whereSeparator: \.isNewline).map(String.init)
        return (current, names)
    }

    func containers(context: String) async throws -> [Container] {
        try await list(context, ["container", "ls", "--all", "--no-trunc"],
            #"{"id":{{json .ID}},"name":{{json .Names}},"state":{{json .State}},"image":{{json .Image}},"ports":{{json .Ports}}}"#)
    }

    func images(context: String) async throws -> [Image] {
        try await list(context, ["image", "ls", "--digests", "--no-trunc"],
            #"{"id":{{json .ID}},"repository":{{json .Repository}},"tag":{{json .Tag}},"digest":{{json .Digest}}}"#)
    }

    func volumes(context: String) async throws -> [Volume] {
        try await list(context, ["volume", "ls"], #"{"name":{{json .Name}},"driver":{{json .Driver}}}"#)
    }

    func stats(context: String) async throws -> [Stats] {
        try await list(context, ["container", "stats", "--no-stream", "--no-trunc"],
            #"{"id":{{json .ID}},"cpu":{{json .CPUPerc}},"memory":{{json .MemUsage}},"network":{{json .NetIO}},"disk":{{json .BlockIO}}}"#)
    }

    @concurrent
    private func list<Item: Decodable & Sendable>(_ context: String, _ args: [String], _ format: String) async throws -> [Item] {
        let rows = try await run(["--context=\(context)"] + args + ["--format", format])
        let decoder = JSONDecoder()
        return try rows.split(whereSeparator: \.isNewline).map { try decoder.decode(Item.self, from: Data($0.utf8)) }
    }

    func prepare(_ action: Action, target: String, context: String) async throws -> Change {
        let invalid = ContainerServiceError("Check the current Docker context, target and state.")
        let configured = try await contexts()
        guard configured.current == context, configured.names.contains(context) else { throw invalid }
        let daemon = try await run(["--context=\(context)", "info", "--format", "{{.ID}}"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !daemon.isEmpty else { throw invalid }
        if action == .pull {
            guard let image = ContainerImageReference(target), image.host == "docker.io" else { throw invalid }
            return Change(context: context, daemonID: daemon, action: action, target: image.id, container: nil)
        }

        guard target.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              let item = try await containers(context: context).first(where: { $0.id == target }) else { throw invalid }
        switch (action, item.state) {
        case (.start, "created"), (.start, "exited"), (.stop, "running"), (.restart, "running"),
             (.delete, "exited"), (.delete, "created"):
            return Change(context: context, daemonID: daemon, action: action, target: target, container: item)
        default:
            throw invalid
        }
    }

    func perform(_ change: Change) async throws {
        // Context names can be repointed while a confirmation is open. Compare
        // both the daemon and the exact immutable ID and state before acting.
        guard try await prepare(change.action, target: change.target, context: change.context) == change else {
            throw ContainerServiceError("The Docker selection changed. Check the inventory and try again.")
        }
        let command = switch change.action {
        case .pull: ["image", "pull", "--quiet", change.target]
        case .delete: ["container", "rm", change.target]
        case .start, .stop, .restart: ["container", change.action.rawValue, change.target]
        }
        try Task.checkCancellation()
        _ = try await run(["--context=\(change.context)"] + command)
    }

    @concurrent
    private static func execute(_ arguments: [String]) async throws -> String {
        var environment = ProcessInfo.processInfo.environment
        let path = [await ShellPathResolver.shared.current(), environment["PATH"], "/usr/local/bin", "/opt/homebrew/bin",
                    "/Applications/Docker.app/Contents/Resources/bin"].compactMap { $0 }.joined(separator: ":")
        environment["PATH"] = path
        let candidates = path.split(separator: ":").filter { $0.hasPrefix("/") }.map { "\($0)/docker" }
        guard let executable = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw ContainerServiceError("Install the Docker CLI to use Docker contexts.")
        }
        try Task.checkCancellation()
        let result = try await WebDesignProcess.run(
            executable: executable, arguments: arguments, cwd: FileManager.default.homeDirectoryForCurrentUser,
            environment: environment, timeout: .seconds(arguments.contains("pull") ? 300 : 30)
        )
        guard result.exitCode == 0 else {
            throw ContainerServiceError("Docker failed. Check the context, daemon and registry access.")
        }
        return result.stdout
    }
}
