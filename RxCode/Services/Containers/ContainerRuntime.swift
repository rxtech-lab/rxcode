import Foundation

nonisolated protocol ContainerRuntime: Sendable {
    func execute(_ arguments: [String], input: Data?) async throws -> Data
}

nonisolated extension ContainerRuntime {
    func execute(_ arguments: [String]) async throws -> Data {
        try await execute(arguments, input: nil)
    }
}

nonisolated struct AppleContainerRuntime: ContainerRuntime {
    static let executable = "/usr/local/bin/container"

    @concurrent
    func execute(_ arguments: [String], input: Data?) async throws -> Data {
        let process = Process()
        let executable = Self.executable
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw ContainerServiceError("Install Apple container to manage local images and containers.")
        }
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let stdin = input == nil ? nil : Pipe()
        if let stdin { process.standardInput = stdin }
        else { process.standardInput = FileHandle.nullDevice }
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        if let stdin, let input {
            defer { try? stdin.fileHandleForWriting.close() }
            try stdin.fileHandleForWriting.write(contentsOf: input)
        }
        let diagnostics = Task.detached { errors.fileHandleForReading.readDataToEndOfFile() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let message = String(decoding: await diagnostics.value, as: UTF8.self).lowercased()
        guard process.terminationStatus == 0 else {
            if message.contains("system start") || message.contains("xpc connection") {
                throw ContainerServiceError("Apple container is offline. Start it from Runtime.")
            }
            if message.contains("unauthorized") || message.contains("denied") || message.contains("401") || message.contains("403") || message.contains("forbidden") {
                throw ContainerRegistryDenied()
            }
            if message.contains("in use") || message.contains("already exists") {
                throw ContainerServiceError("This resource is already in use. Refresh and check its containers or choose a new name.")
            }
            if message.contains("not found") {
                throw ContainerServiceError("Resource not found. Check the image reference or refresh the local list.")
            }
            throw ContainerServiceError("Apple container could not complete the operation (exit \(process.terminationStatus)). Check the runtime and registry connection.")
        }
        return data
    }
}

nonisolated enum ContainerAction: Sendable {
    case createVolume(String)
    case deleteVolume(ContainerVolume)
    case tag(LocalContainerImage, as: ContainerImageReference)
    case restart(ManagedContainerInfo)
    case pull(ContainerImageReference)
    case removeImage(LocalContainerImage)
    case publish(LocalContainerImage, to: ContainerImageReference)
    case run(LocalContainerImage, name: String, options: ContainerRunOptions = .init())
    case start(ManagedContainerInfo)
    case stop(ManagedContainerInfo)
    case recreate(ManagedContainerInfo, with: LocalContainerImage, name: String)
    case delete(ManagedContainerInfo)

    var transferTarget: ContainerImageReference? {
        switch self {
        case .pull(let target), .publish(_, let target): target
        default: nil
        }
    }

    var title: String {
        switch self {
        case .createVolume: "Create Volume"
        case .deleteVolume: "Delete Volume"
        case .tag: "Add Tag"
        case .restart: "Restart Container"
        case .pull: "Pull Image"
        case .removeImage: "Remove Image"
        case .publish: "Publish Image"
        case .run: "Run Container"
        case .start: "Start Container"
        case .stop: "Stop Container"
        case .recreate: "Recreate Container"
        case .delete: "Delete Container"
        }
    }
}

nonisolated protocol ContainerLifecycle: Sendable {
    func inventory() async throws -> ContainerInventory
    func samples() async throws -> [ContainerSample]
    func perform(_ action: ContainerAction) async throws
}

actor AppleContainerLifecycle: ContainerLifecycle {
    private let runtime: any ContainerRuntime
    private let routes: @Sendable () async -> [String: [String]]?
    private var busy = false

    init(runtime: any ContainerRuntime = AppleContainerRuntime(),
         routes: @escaping @Sendable () async -> [String: [String]]? = { nil }) {
        self.runtime = runtime
        self.routes = routes
    }

    func inventory() async throws -> ContainerInventory {
        async let images = runtime.execute(["image", "list", "--format", "json"])
        async let instances = runtime.execute(["list", "--all", "--format", "json"])
        async let volumes = runtime.execute(["volume", "list", "--format", "json"])
        var inventory = try await ContainerInventory(images: AppleContainerInventory.images(images),
            containers: AppleContainerInventory.containers(instances, routes: routes()))
        do {
            inventory.volumes = try await AppleContainerInventory.volumes(volumes)
        } catch {
            inventory.volumeError = error.localizedDescription
        }
        return inventory
    }

    func samples() async throws -> [ContainerSample] {
        let data = try await runtime.execute(["stats", "--no-stream", "--format", "json"])
        return try JSONDecoder().decode([ContainerSample].self, from: data)
    }

    static func validIdentifier(_ id: String) -> Bool {
        id.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_.-]*/) != nil
    }

    static func validName(_ name: String) -> Bool {
        name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_.-]{1,62}/) != nil
    }

    func perform(_ action: ContainerAction) async throws {
        guard !busy else { throw ContainerServiceError("A container action is already running.") }
        busy = true
        defer { busy = false }

        if case let .pull(image) = action {
            _ = try await runtime.execute(["image", "pull", "--progress", "none", image.id])
            return
        }

        // Revalidate the selection after the confirmation dialog. Tags and IDs can
        // also be changed outside the app while the window is open.
        let current = try await inventory()
        let stale = ContainerServiceError("The local selection changed. Refresh and try again.")
        func checked(_ image: LocalContainerImage) throws -> String {
            guard current.image(for: image.reference)?.digest == image.digest else { throw stale }
            return image.id
        }
        func checkedID(_ item: ManagedContainerInfo) throws -> String {
            guard Self.validIdentifier(item.id), current.containers.contains(where: {
                $0.id == item.id && $0.digest == item.digest && $0.state == item.state && $0.reference == item.reference
                    && $0.mounts == item.mounts && $0.mappings == item.mappings
            }) else { throw stale }
            return item.id
        }
        func launch(_ image: LocalContainerImage, name: String) throws -> [String] {
            guard Self.validName(name), !current.containers.contains(where: { $0.id == name }) else {
                throw ContainerServiceError("Choose an unused container name of 2–63 characters.")
            }
            return ["--name", name, try checked(image)]
        }

        let command: [String]
        switch action {
        case .pull: return
        case .createVolume(let name):
            guard Self.validName(name), current.volumeError == nil,
                  !current.volumes.contains(where: { $0.name == name }) else {
                throw ContainerServiceError("Choose an unused volume name.")
            }
            command = ["volume", "create", name]
        case .deleteVolume(let volume):
            guard Self.validIdentifier(volume.name), current.volumes.contains(volume),
                  current.users(of: volume).isEmpty else { throw stale }
            command = ["volume", "delete", volume.name]
        case let .tag(image, target):
            guard !target.pinned, current.image(for: target) == nil else {
                throw ContainerServiceError("Choose an unused image tag.")
            }
            command = ["image", "tag", try checked(image), target.id]
        case .restart(let item):
            guard item.running else { throw stale }
            let id = try checkedID(item)
            _ = try await runtime.execute(["stop", id])
            command = ["start", id]
        case .removeImage(let image):
            command = ["image", "delete", try checked(image)]
        case let .publish(image, target):
            let source = try checked(image)
            guard !target.pinned else { throw ContainerServiceError("Choose a destination tag.") }
            if source != target.id {
                if let local = current.image(for: target) {
                    guard local.digest == image.digest else { throw ContainerServiceError("A different local image already uses this tag.") }
                } else {
                    _ = try await runtime.execute(["image", "tag", source, target.id])
                }
            }
            command = ["image", "push", "--progress", "none", target.id]
        case let .run(image, name, options):
            command = try ["run", "--detach"] + options.arguments(in: current) + launch(image, name: name)
        case .start(let item):
            command = ["start", try checkedID(item)]
        case .stop(let item):
            command = ["stop", try checkedID(item)]
        case .delete(let item):
            guard item.state == "stopped" else { throw stale }
            command = ["delete", try checkedID(item)]
        case let .recreate(item, image, name):
            _ = try checkedID(item)
            guard item.state == "stopped", item.needsRecreation(with: image) else { throw stale }
            // The CLI has no atomic replace operation. Keep the stopped original
            // as a rollback point until the user explicitly deletes it.
            let mounts = try item.mounts.flatMap { ["--mount", try $0.argument()] }
            let ports = item.mappings.flatMap { ["--publish", $0.argument] }
            command = ["create"] + mounts + ports + (try launch(image, name: name))
        }
        _ = try await runtime.execute(command)
    }
}
