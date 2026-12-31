import Foundation

/// Read-only inspection and validated lifecycle commands for Docker on a remote runtime.
/// Never carries raw shell commands, container environments, or registry credentials.
public enum RuntimeDockerCommand: Codable, Sendable, Equatable {
    case status
    case inventory
    case stats
    case logs(containerID: String, tail: Int)
    case action(RuntimeDockerAction)
}

public enum RuntimeDockerAction: Codable, Sendable, Equatable {
    case start(id: String)
    case stop(id: String)
    case restart(id: String)
    case delete(id: String)
    case pull(image: String)
    case removeImage(id: String)
    case createVolume(name: String)
    case deleteVolume(name: String)
}

public struct RuntimeDockerStatus: Codable, Sendable, Equatable {
    public let installed: Bool
    public let running: Bool
    public let clientVersion: String?
    public let serverVersion: String?
    public let operatingSystem: String?
    public let architecture: String?
    public let cpus: Int?
    public let memoryBytes: Int64?
    public let error: String?

    public init(
        installed: Bool,
        running: Bool,
        clientVersion: String? = nil,
        serverVersion: String? = nil,
        operatingSystem: String? = nil,
        architecture: String? = nil,
        cpus: Int? = nil,
        memoryBytes: Int64? = nil,
        error: String? = nil
    ) {
        self.installed = installed
        self.running = running
        self.clientVersion = clientVersion
        self.serverVersion = serverVersion
        self.operatingSystem = operatingSystem
        self.architecture = architecture
        self.cpus = cpus
        self.memoryBytes = memoryBytes
        self.error = error
    }
}

public struct RuntimeDockerMount: Codable, Sendable, Equatable {
    public let kind: String
    public let source: String
    public let destination: String
    public let readOnly: Bool

    public init(kind: String, source: String, destination: String, readOnly: Bool) {
        self.kind = kind
        self.source = source
        self.destination = destination
        self.readOnly = readOnly
    }
}

public struct RuntimeDockerContainer: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let image: String
    public let imageID: String
    public let state: String
    public let statusText: String
    public let ports: String
    public let createdAt: String?
    public let mounts: [RuntimeDockerMount]
    public let networks: [String]

    public init(
        id: String,
        name: String,
        image: String,
        imageID: String,
        state: String,
        statusText: String,
        ports: String,
        createdAt: String? = nil,
        mounts: [RuntimeDockerMount] = [],
        networks: [String] = []
    ) {
        self.id = id
        self.name = name
        self.image = image
        self.imageID = imageID
        self.state = state
        self.statusText = statusText
        self.ports = ports
        self.createdAt = createdAt
        self.mounts = mounts
        self.networks = networks
    }
}

public struct RuntimeDockerImage: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let repository: String
    public let tag: String
    public let digest: String
    public let size: String?

    public init(
        id: String,
        repository: String,
        tag: String,
        digest: String,
        size: String? = nil
    ) {
        self.id = id
        self.repository = repository
        self.tag = tag
        self.digest = digest
        self.size = size
    }
}

public struct RuntimeDockerVolume: Codable, Sendable, Equatable, Identifiable {
    public let name: String
    public let driver: String?
    public let mountpoint: String?
    public let createdAt: String?

    public var id: String { name }

    public init(
        name: String,
        driver: String? = nil,
        mountpoint: String? = nil,
        createdAt: String? = nil
    ) {
        self.name = name
        self.driver = driver
        self.mountpoint = mountpoint
        self.createdAt = createdAt
    }
}

public struct RuntimeDockerStats: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let cpuPercent: Double
    public let memoryUsageBytes: Int64
    public let memoryLimitBytes: Int64
    public let networkRxBytes: Int64
    public let networkTxBytes: Int64
    public let blockReadBytes: Int64
    public let blockWriteBytes: Int64
    public let pids: Int

    public init(
        id: String,
        cpuPercent: Double,
        memoryUsageBytes: Int64,
        memoryLimitBytes: Int64,
        networkRxBytes: Int64,
        networkTxBytes: Int64,
        blockReadBytes: Int64,
        blockWriteBytes: Int64,
        pids: Int
    ) {
        self.id = id
        self.cpuPercent = cpuPercent
        self.memoryUsageBytes = memoryUsageBytes
        self.memoryLimitBytes = memoryLimitBytes
        self.networkRxBytes = networkRxBytes
        self.networkTxBytes = networkTxBytes
        self.blockReadBytes = blockReadBytes
        self.blockWriteBytes = blockWriteBytes
        self.pids = pids
    }
}

public struct RuntimeDockerReply: Codable, Sendable, Equatable {
    public var status: RuntimeDockerStatus?
    public var containers: [RuntimeDockerContainer]?
    public var images: [RuntimeDockerImage]?
    public var volumes: [RuntimeDockerVolume]?
    public var volumeError: String?
    public var stats: [RuntimeDockerStats]?
    public var logs: String?

    public init(
        status: RuntimeDockerStatus? = nil,
        containers: [RuntimeDockerContainer]? = nil,
        images: [RuntimeDockerImage]? = nil,
        volumes: [RuntimeDockerVolume]? = nil,
        volumeError: String? = nil,
        stats: [RuntimeDockerStats]? = nil,
        logs: String? = nil
    ) {
        self.status = status
        self.containers = containers
        self.images = images
        self.volumes = volumes
        self.volumeError = volumeError
        self.stats = stats
        self.logs = logs
    }
}
