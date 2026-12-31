import Foundation
import RuntimeProtocol

extension RemoteAgents {
    /// Cached status for a paired remote runtime, if it has responded.
    public static func status(for machineID: String) -> RuntimeStatus? {
        RuntimeDirectory.shared.statuses[machineID]
    }

    /// Active connection route ("Direct" or "Encrypted relay") when reachable.
    public static func route(for machineID: String) -> String? {
        RuntimeDirectory.shared.routes[machineID]
    }

    /// Last status error reported for a paired remote runtime, if any.
    public static func statusError(for machineID: String) -> String? {
        RuntimeDirectory.shared.statusErrors[machineID]
    }

    /// Refreshes status and capabilities for a single paired runtime.
    public static func refreshMachine(_ machineID: String) async throws {
        guard let machine = RuntimeDirectory.shared.machines.first(where: { $0.id == machineID }) else {
            throw RuntimeFailure(String(localized: "This runtime is no longer paired.", bundle: .module))
        }
        try await RuntimeDirectory.shared.refresh(machine)
    }

    /// Sends a typed Docker inspection or lifecycle command to a paired remote runtime.
    public static func docker(_ command: RuntimeDockerCommand, on machineID: String) async throws -> RuntimeDockerReply {
        let reply = try await request(.docker(command), on: machineID)
        guard let docker = reply.docker else {
            throw RuntimeFailure(String(localized: "Missing Docker response from runtime.", bundle: .module))
        }
        return docker
    }

    /// Sends a typed Kubernetes or Helm command to a paired remote runtime.
    public static func kubernetes(_ command: RuntimeKubernetesCommand, on machineID: String) async throws -> RuntimeKubernetesReply {
        let reply = try await request(.kubernetes(command), on: machineID)
        guard let kubernetes = reply.kubernetes else {
            throw RuntimeFailure(String(localized: "Missing Kubernetes response from runtime.", bundle: .module))
        }
        return kubernetes
    }
}
