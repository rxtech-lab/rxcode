import Foundation

nonisolated struct LocalContainerImage: Identifiable, Sendable {
    let reference: ContainerImageReference
    let digest: String
    let platforms: [String]
    let exposedPorts: [String]
    var rawID: String? = nil
    var sizeText: String? = nil
    var id: String { rawID.map { "\(reference.id)#\($0)" } ?? reference.id }

    func hasUpdate(_ manifest: RegistryManifest) -> Bool {
        guard !reference.pinned, let latest = manifest.digest, !latest.isEmpty, !digest.isEmpty else { return false }
        return digest != latest && !manifest.variants.contains(digest)
    }
}

nonisolated struct ContainerMount: Equatable, Sendable {
    let kind: String
    let source: String
    let destination: String
    let readOnly: Bool

    func argument() throws -> String {
        guard ["Bind mount", "Named volume"].contains(kind),
              !source.contains(","), !destination.contains(",") else {
            throw ContainerServiceError("This mount cannot be safely reproduced with the runtime’s mount syntax.")
        }
        let type = kind == "Bind mount" ? "bind" : "volume"
        return "type=\(type),source=\(source),target=\(destination)" + (readOnly ? ",readonly" : "")
    }
}

nonisolated struct ContainerPortMapping: Decodable, Equatable, Sendable {
    let hostAddress, proto: String
    let hostPort, containerPort: UInt16
    let count: UInt16?

    private func range(_ port: UInt16) -> String {
        guard let count, count > 1 else { return String(port) }
        return "\(port)-\(Int(port) + Int(count) - 1)"
    }

    var description: String { "\(hostAddress):\(range(hostPort)) → \(range(containerPort))/\(proto)" }
    var argument: String {
        let address = hostAddress.contains(":") ? "[\(hostAddress)]" : hostAddress
        return "\(address):\(range(hostPort)):\(range(containerPort))/\(proto)"
    }
}

nonisolated struct ManagedContainerInfo: Identifiable, Sendable {
    let id: String
    let state: String
    let reference: ContainerImageReference
    let digest: String
    let mounts: [ContainerMount]
    let mappings: [ContainerPortMapping]
    var rawID: String? = nil
    var customPublishedPorts: [String]? = nil
    var rawImageName: String? = nil
    var statusDetail: String? = nil
    var actionID: String { rawID ?? id }
    var targetID: String { actionID }
    var statsKey: String { id }
    var imageDisplayName: String { rawImageName?.isEmpty == false ? rawImageName! : reference.id }
    var publishedPorts: [String] { customPublishedPorts ?? mappings.map(\.description) }
    /// nil means there is no route provider. An empty result means no configured routes.
    let routes: [String]?
    var cpus: Int?
    var memory: Int64?
    var started: String?
    var networks: [String] = []
    var running: Bool { state == "running" }
    var isStopped: Bool { state == "stopped" || state == "exited" || state == "created" }

    func needsRecreation(with image: LocalContainerImage) -> Bool {
        reference == image.reference && !reference.pinned && digest != image.digest
    }
}

nonisolated struct ContainerVolume: Decodable, Identifiable, Equatable, Sendable {
    let name: String
    let driver, format, creationDate: String?
    let sizeInBytes: Int64?
    var id: String { name }
}

nonisolated struct ContainerInventory: Sendable {
    var images: [LocalContainerImage] = []
    var containers: [ManagedContainerInfo] = []

    var volumes: [ContainerVolume] = []
    var volumeError: String?

    func users(of volume: ContainerVolume) -> [ManagedContainerInfo] {
        containers.filter { item in
            item.mounts.contains { $0.kind == "Named volume" && $0.source == volume.name }
        }
    }

    func tags(for image: LocalContainerImage) -> [LocalContainerImage] {
        images.filter { !$0.reference.pinned && $0.digest == image.digest }.sorted { $0.id < $1.id }
    }

    func image(for reference: ContainerImageReference) -> LocalContainerImage? {
        images.first { $0.reference == reference }
    }
}

/// Decode only display metadata. Process arguments, environment and unrelated labels
/// from the runtime must never be forwarded to the UI or diagnostics.
nonisolated enum AppleContainerInventory {
    private struct Descriptor: Decodable { let digest: String }
    private struct Platform: Decodable { let os, architecture: String }
    private struct Image: Decodable {
        struct Configuration: Decodable {
            let name: String
            let descriptor: Descriptor
        }
        struct Variant: Decodable {
            struct Config: Decodable {
                struct Settings: Decodable {
                    struct Port: Decodable {}
                    let ExposedPorts: [String: Port]?
                }
                let config: Settings?
            }
            let platform: Platform
            let config: Config?
        }
        let configuration: Configuration
        let variants: [Variant]
    }

    private struct Instance: Decodable {
        struct Configuration: Decodable {
            struct Source: Decodable {
                let reference: String
                let descriptor: Descriptor
            }
            struct Mount: Decodable {
                struct Kind: Decodable {
                    struct Volume: Decodable { let name: String }
                    struct Flag: Decodable {}
                    let volume: Volume?
                    let virtiofs, tmpfs: Flag?
                }
                let type: Kind
                let source, destination: String
                let options: [String]

                var info: ContainerMount {
                    let kind = type.volume != nil ? "Named volume" : type.virtiofs != nil ? "Bind mount" :
                        type.tmpfs != nil ? "Temporary" : "Block device"
                    return .init(kind: kind, source: type.volume?.name ?? source,
                                 destination: destination, readOnly: options.contains("ro"))
                }
            }
            struct Resources: Decodable {
                let cpus: Int?
                let memoryInBytes: Int64?
            }
            let resources: Resources?
            let id: String
            let image: Source
            let mounts: [Mount]
            let publishedPorts: [ContainerPortMapping]
        }
        struct Status: Decodable {
            struct Network: Decodable { let network, ipv4Address, ipv6Address: String? }
            let state: String
            let startedDate: String?
            let networks: [Network]?
        }
        let configuration: Configuration
        let status: Status
    }

    static func volumes(_ data: Data) throws -> [ContainerVolume] {
        struct Volume: Decodable { let configuration: ContainerVolume }
        return try JSONDecoder().decode([Volume].self, from: data).map(\.configuration)
    }

    static func images(_ data: Data) throws -> [LocalContainerImage] {
        try JSONDecoder().decode([Image].self, from: data).compactMap { image in
            guard let reference = ContainerImageReference(image.configuration.name) else { return nil }
            let ports = image.variants.flatMap { ($0.config?.config?.ExposedPorts ?? [:]).keys }
            let platforms = image.variants.map(\.platform)
                .filter { $0.os != "unknown" && $0.architecture != "unknown" }
                .map { "\($0.os)/\($0.architecture)" }
            return .init(reference: reference, digest: image.configuration.descriptor.digest,
                         platforms: Array(Set(platforms)).sorted(), exposedPorts: Array(Set(ports)).sorted())
        }
    }

    static func containers(_ data: Data, routes: [String: [String]]?) throws -> [ManagedContainerInfo] {
        try JSONDecoder().decode([Instance].self, from: data).compactMap { instance in
            let config = instance.configuration
            guard let reference = ContainerImageReference(config.image.reference) else { return nil }
            return .init(id: config.id, state: instance.status.state, reference: reference,
                         digest: config.image.descriptor.digest, mounts: config.mounts.map(\.info),
                         mappings: config.publishedPorts, routes: routes.map { $0[config.id] ?? [] },
                         cpus: config.resources?.cpus, memory: config.resources?.memoryInBytes,
                         started: instance.status.startedDate, networks: instance.status.networks?.map {
                             [$0.network, $0.ipv4Address, $0.ipv6Address].compactMap { $0 }.joined(separator: "  ·  ")
                         } ?? [])
        }
    }
}

nonisolated struct ContainerRunOptions: Sendable {
    var cpus = ""
    var memory = ""
    var hostPort = ""
    var guestPort = ""
    var volume = ""
    var destination = "/data"
    var readOnly = false

    func arguments(in inventory: ContainerInventory) throws -> [String] {
        var args: [String] = []
        if !cpus.isEmpty {
            guard let count = UInt16(cpus), count > 0 else { throw ContainerServiceError("Enter a positive CPU count.") }
            args += ["--cpus", String(count)]
        }
        if !memory.isEmpty {
            guard let size = UInt32(memory), size > 0 else { throw ContainerServiceError("Enter memory in MiB.") }
            args += ["--memory", "\(size)M"]
        }
        if !hostPort.isEmpty || !guestPort.isEmpty {
            guard let host = UInt16(hostPort), host > 0, let guest = UInt16(guestPort), guest > 0 else {
                throw ContainerServiceError("Enter both TCP ports between 1 and 65535.")
            }
            args += ["--publish", "127.0.0.1:\(host):\(guest)/tcp"]
        }
        if !volume.isEmpty {
            guard inventory.volumes.contains(where: { $0.name == volume }), destination.hasPrefix("/"),
                  !destination.contains(",") else {
                throw ContainerServiceError("Choose an existing volume and an absolute mount path without commas.")
            }
            let mount = ContainerMount(kind: "Named volume", source: volume, destination: destination, readOnly: readOnly)
            args += ["--mount", try mount.argument()]
        }
        return args
    }
}
