import Foundation
import RuntimeProtocol
import RxCodeChatKit

/// Identifies whether an infrastructure browser (Containers or Kubernetes) targets
/// this Mac or a paired remote Linux runtime.
nonisolated enum RemoteRuntimeTarget: Hashable, Sendable {
    case local
    case remote(String)

    var isRemote: Bool {
        if case .remote = self { return true }
        return false
    }

    var machineID: String? {
        if case .remote(let id) = self { return id }
        return nil
    }
}

@MainActor
extension RemoteRuntimeTarget {
    var displayName: String {
        switch self {
        case .local:
            return "This Mac"
        case .remote(let id):
            return RemoteAgents.machines.first { $0.id == id }?.name ?? "Remote Runtime"
        }
    }

    var isPaired: Bool {
        switch self {
        case .local: return true
        case .remote(let id): return RemoteAgents.machines.contains { $0.id == id }
        }
    }

    var isConnected: Bool {
        switch self {
        case .local: return true
        case .remote(let id): return RemoteAgents.route(for: id) != nil
        }
    }

    var route: String? {
        switch self {
        case .local: return "Local"
        case .remote(let id): return RemoteAgents.route(for: id)
        }
    }

    var status: RuntimeStatus? {
        switch self {
        case .local: return nil
        case .remote(let id): return RemoteAgents.status(for: id)
        }
    }

    var canMutate: Bool {
        switch self {
        case .local: return true
        case .remote(let id): return RemoteAgents.status(for: id)?.permissions.contains(.maintenance) == true
        }
    }

    /// Returns a user-facing error if the remote runtime cannot handle `capability`.
    func availabilityError(for capability: RuntimeCapability, featureName: String) -> String? {
        guard case .remote(let id) = self else { return nil }
        guard let machine = RemoteAgents.machines.first(where: { $0.id == id }) else {
            return "This remote runtime is no longer paired. Choose This Mac or another paired runtime."
        }
        guard let status = RemoteAgents.status(for: id) else {
            if let reason = RemoteAgents.statusError(for: id) {
                return reason
            }
            return "\(machine.name) is offline or unreachable. Check that the runtime is running and try again."
        }
        if !status.supports(capability) {
            return "Update the runtime on \(machine.name) to view \(featureName)."
        }
        if !status.allows(capability) {
            return "This Mac does not have permission to view \(featureName) on \(machine.name)."
        }
        return nil
    }
}
