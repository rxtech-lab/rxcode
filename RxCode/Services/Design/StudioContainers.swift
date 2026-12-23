import Darwin
import Foundation

nonisolated struct StudioContainer: Codable, Identifiable, Sendable {
    let id: UUID
    let name: String
    let image: String
    let host: UInt16
    let guest: UInt16
    let destination: String

    var runtimeID: String { "studio-" + id.uuidString.lowercased() }
    var volume: String { runtimeID + "-data" }

    func instance(in inventory: ContainerInventory) -> ManagedContainerInfo? {
        inventory.containers.first { item in
            item.id == runtimeID && item.reference.id == image &&
            item.mappings.contains { $0.hostAddress == "127.0.0.1" && $0.hostPort == host && $0.containerPort == guest } &&
            item.mounts.contains { $0.kind == "Named volume" && $0.source == volume && $0.destination == destination }
        }
    }

    func ready(in inventory: ContainerInventory) -> Bool {
        guard instance(in: inventory)?.running == true else { return false }
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { return false }
        defer { Darwin.close(socket) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        address.sin_port = host.bigEndian
        var timeout = timeval(tv_sec: 0, tv_usec: 250_000)
        setsockopt(socket, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }
}

/// Configurations refer to dedicated IDE containers. The name and volume are
/// generated together so typing a label can never take over an existing service.
actor StudioContainers {
    static let shared = StudioContainers()
    let lifecycle: any ContainerLifecycle
    private var active: Set<StudioServiceScope> = []

    init(lifecycle: any ContainerLifecycle = AppleContainerLifecycle()) { self.lifecycle = lifecycle }

    func list(_ scope: StudioServiceScope) throws -> [StudioContainer] {
        let file = scope.directory.appending(path: "containers.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([StudioContainer].self, from: Data(contentsOf: file))
    }

    private func save(_ values: [StudioContainer], _ scope: StudioServiceScope) throws {
        try FileManager.default.createDirectory(at: scope.directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(values).write(to: scope.directory.appending(path: "containers.json"), options: .atomic)
        DispatchQueue.main.async { NotificationCenter.default.post(name: .studioEditorChanged, object: scope) }
    }

    func add(_ config: StudioContainer, in scope: StudioServiceScope) throws {
        let current = try list(scope)
        guard !active.contains(scope), !current.contains(where: { $0.name == config.name || $0.host == config.host }),
              !config.name.isEmpty, config.host > 0, config.guest > 0, config.destination.hasPrefix("/"),
              !config.destination.contains(",") else {
            throw ContainerServiceError("Use an unused name and local port, two valid TCP ports and an absolute data path.")
        }
        try save(current + [config], scope)
    }

    func ready(_ configs: [StudioContainer], inventory: ContainerInventory) -> [StudioContainer] {
        configs.filter { $0.ready(in: inventory) }
    }

    func endpoints(_ scope: StudioServiceScope) async throws -> Data {
        var running: [StudioContainer] = []
        if let configs = try? list(scope), !configs.isEmpty, let inventory = try? await lifecycle.inventory() {
            running = ready(configs, inventory: inventory)
        }
        let values: [[String: Any]] = running.map { ["name": $0.name, "host": "127.0.0.1", "port": Int($0.host)] }
        return try JSONSerialization.data(withJSONObject: ["ok": true, "value": values])
    }

    enum Command: String, Sendable { case start = "Start", stop = "Stop", restart = "Restart", remove = "Remove" }

    func run(_ command: Command, id: UUID, in scope: StudioServiceScope) async throws {
        guard let config = try list(scope).first(where: { $0.id == id }), active.insert(scope).inserted else {
            throw ContainerServiceError("Service busy or removed. Refresh and try again.")
        }
        defer { active.remove(scope) }
        let inventory = try await lifecycle.inventory()
        let item = config.instance(in: inventory)
        if item == nil && inventory.containers.contains(where: { $0.id == config.runtimeID }) {
            throw ContainerServiceError("The container configuration changed outside Studio. Check it in Containers.")
        }
        switch command {
        case .start:
            if let item {
                if !item.running { try await lifecycle.perform(.start(item)) }
            } else {
                guard let image = inventory.images.first(where: { $0.id == config.image }) else {
                    throw ContainerServiceError("Pull this image in Containers first.")
                }
                guard inventory.volumeError == nil else { throw ContainerServiceError("Volume list unavailable.") }
                if !inventory.volumes.contains(where: { $0.name == config.volume }) {
                    try await lifecycle.perform(.createVolume(config.volume))
                }
                let options = ContainerRunOptions(hostPort: String(config.host), guestPort: String(config.guest),
                                                  volume: config.volume, destination: config.destination)
                try await lifecycle.perform(.run(image, name: config.runtimeID, options: options))
            }
        case .stop:
            if let item, item.running { try await lifecycle.perform(.stop(item)) }
        case .restart:
            if let item { try await lifecycle.perform(.restart(item)) }
        case .remove:
            guard inventory.volumeError == nil else { throw ContainerServiceError("Volume list unavailable.") }
            if let item {
                guard !item.running else { throw ContainerServiceError("Stop the service before removal.") }
                try await lifecycle.perform(.delete(item))
            }
            if let volume = inventory.volumes.first(where: { $0.name == config.volume }) {
                try await lifecycle.perform(.deleteVolume(volume))
            }
            try save(list(scope).filter { $0.id != id }, scope)
        }
    }
}
