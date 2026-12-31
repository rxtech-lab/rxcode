import Foundation
import RuntimeProtocol
import RxCodeChatKit

/// Manages Docker inventory, live stats, logs, and lifecycle operations on a paired remote runtime.
actor RemoteDockerLifecycle: ContainerLifecycle {
    typealias Send = @Sendable (RuntimeDockerCommand) async throws -> RuntimeDockerReply

    let machineID: String
    private let send: Send
    private var idByRawID: [String: String] = [:]

    init(machineID: String, send: Send? = nil) {
        self.machineID = machineID
        if let send {
            self.send = send
        } else {
            self.send = { command in
                try await RemoteAgents.docker(command, on: machineID)
            }
        }
    }

    func status() async -> ContainerSystemStatus? {
        guard let info = try? await rawStatus() else { return nil }
        return Self.mapStatus(info)
    }

    func rawStatus() async throws -> RuntimeDockerStatus {
        let reply = try await send(.status)
        guard let info = reply.status else {
            throw ContainerServiceError("Could not read Docker status from this runtime.")
        }
        return info
    }

    func detailedStatus() async -> RuntimeDockerStatus? {
        try? await rawStatus()
    }

    nonisolated static func mapStatus(_ info: RuntimeDockerStatus) -> ContainerSystemStatus {
        let host: ContainerSystemStatus.Host? = if let os = info.operatingSystem, let arch = info.architecture {
            ContainerSystemStatus.Host(
                architecture: arch,
                cpus: info.cpus ?? 0,
                operatingSystem: os
            )
        } else {
            nil
        }
        return ContainerSystemStatus(
            client: info.clientVersion.map { .init(version: $0) },
            server: info.serverVersion.map { .init(version: $0) },
            host: host,
            status: info.running ? "running" : (info.installed ? "stopped" : "unavailable")
        )
    }

    func inventory() async throws -> ContainerInventory {
        let reply = try await send(.inventory)
        let mapped = Self.mapInventory(reply)
        var mapping: [String: String] = [:]
        for container in mapped.containers {
            if let rawID = container.rawID {
                mapping[rawID] = container.id
            }
        }
        idByRawID = mapping
        return mapped
    }

    func samples() async throws -> [ContainerSample] {
        let reply = try await send(.stats)
        let stats = reply.stats ?? []
        return Self.mapSamples(stats, idByRawID: idByRawID)
    }

    func logs(for item: ManagedContainerInfo, tail: Int = 500) async throws -> String {
        try await logs(containerID: item.actionID, tail: tail)
    }

    func logs(containerID: String, tail: Int = 500) async throws -> String {
        let reply = try await send(.logs(containerID: containerID, tail: tail))
        return reply.logs ?? ""
    }

    func perform(_ action: ContainerAction) async throws {
        let command: RuntimeDockerAction
        switch action {
        case .start(let item):
            command = .start(id: item.actionID)
        case .stop(let item):
            command = .stop(id: item.actionID)
        case .restart(let item):
            command = .restart(id: item.actionID)
        case .delete(let item):
            command = .delete(id: item.actionID)
        case .pull(let reference):
            command = .pull(image: reference.id)
        case .removeImage(let image):
            let target = (image.reference.repository == "<none>" || image.reference.version == "<none>")
                ? (image.rawID ?? image.digest)
                : image.reference.id
            command = .removeImage(id: target)
        case .createVolume(let name):
            command = .createVolume(name: name)
        case .deleteVolume(let volume):
            command = .deleteVolume(name: volume.name)
        case .tag, .publish, .run, .recreate:
            throw ContainerServiceError("\(action.title) is only supported for local Apple container.")
        }
        _ = try await send(.action(command))
    }

    nonisolated static func mapInventory(_ reply: RuntimeDockerReply) -> ContainerInventory {
        let images = (reply.images ?? []).map { image -> LocalContainerImage in
            let ref = imageReference(repository: image.repository, tag: image.tag, fallbackID: image.id)
            let digest = (image.digest.isEmpty || image.digest == "<none>") ? image.id : image.digest
            return LocalContainerImage(
                reference: ref,
                digest: digest,
                platforms: [],
                exposedPorts: [],
                rawID: image.id,
                sizeText: image.size
            )
        }

        let containers = (reply.containers ?? []).map { row -> ManagedContainerInfo in
            let displayID = row.name.isEmpty ? String(row.id.prefix(12)) : row.name
            let ref = parseContainerImage(row.image)
            let mounts = row.mounts.map {
                ContainerMount(kind: $0.kind, source: $0.source, destination: $0.destination, readOnly: $0.readOnly)
            }
            let ports = row.ports
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return ManagedContainerInfo(
                id: displayID,
                state: row.state,
                reference: ref,
                digest: row.imageID.isEmpty ? row.image : row.imageID,
                mounts: mounts,
                mappings: [],
                rawID: row.id,
                customPublishedPorts: ports,
                rawImageName: row.image,
                statusDetail: row.statusText.isEmpty ? nil : row.statusText,
                routes: nil,
                cpus: nil,
                memory: nil,
                started: row.createdAt,
                networks: row.networks
            )
        }

        let volumes = (reply.volumes ?? []).map { volume in
            ContainerVolume(
                name: volume.name,
                driver: volume.driver,
                format: nil,
                creationDate: volume.createdAt,
                sizeInBytes: nil
            )
        }

        return ContainerInventory(
            images: images,
            containers: containers,
            volumes: volumes,
            volumeError: reply.volumeError
        )
    }

    nonisolated static func mapSamples(
        _ stats: [RuntimeDockerStats],
        idByRawID: [String: String]
    ) -> [ContainerSample] {
        stats.map { stat in
            ContainerSample(
                id: idByRawID[stat.id] ?? stat.id,
                cpuUtilization: stat.cpuPercent / 100.0,
                memoryUsageBytes: stat.memoryUsageBytes,
                memoryLimitBytes: stat.memoryLimitBytes,
                networkRxBytes: stat.networkRxBytes,
                networkTxBytes: stat.networkTxBytes,
                blockReadBytes: stat.blockReadBytes,
                blockWriteBytes: stat.blockWriteBytes,
                numProcesses: stat.pids
            )
        }
    }

    nonisolated static func imageReference(
        repository: String,
        tag: String,
        fallbackID: String
    ) -> ContainerImageReference {
        if repository != "<none>" && !repository.isEmpty {
            let candidate = (tag == "<none>" || tag.isEmpty) ? repository : "\(repository):\(tag)"
            if let parsed = ContainerImageReference(candidate) {
                return parsed
            }
            return ContainerImageReference(
                rawHost: "docker.io",
                repository: repository,
                version: (tag == "<none>" || tag.isEmpty) ? "latest" : tag
            )
        }
        let short = fallbackID.hasPrefix("sha256:") ? String(fallbackID.dropFirst(7).prefix(12)) : String(fallbackID.prefix(12))
        return ContainerImageReference(rawHost: "local", repository: "<none>", version: short.isEmpty ? "untagged" : short)
    }

    nonisolated static func parseContainerImage(_ raw: String) -> ContainerImageReference {
        if let parsed = ContainerImageReference(raw) {
            return parsed
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return ContainerImageReference(rawHost: "local", repository: trimmed.isEmpty ? "unknown" : trimmed, version: "custom")
    }
}
