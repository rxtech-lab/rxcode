import ImageIO
import RuntimeProtocol
import RxAgentManagement
import RxCodeCore
import SwiftUI

extension RemoteAgentContact {
    public var canEditAvatar: Bool {
        canEdit && status?.allows(.agents) == true && status?.allows(.agentProfiles) == true
    }

    public var sharesArtwork: Bool {
        status?.allows(.agentArtwork) == true && status?.supports(.agentAvatars) == true
    }

    /// Keep all other fields on the current host profile, including model and memory.
    @MainActor public func saveAvatar(look: String?, artwork: Data?) async throws {
        guard canEditAvatar else { throw RuntimeFailure("Agent editing is unavailable.") }
        if sharesArtwork {
            _ = try await RemoteAgents.request(.saveAgentLook(agent.id, expectedLook: agent.petLookId,
                expectedRevision: agent.avatarRevision, look: look, png: artwork), on: machineID)
        } else {
            guard artwork == nil else { throw RuntimeFailure("Update the runtime to share custom avatars.") }
            let directory = RuntimeDirectory.shared
            try await directory.refreshAgents(machine)
            guard var latest = directory.agents[machineID]?.first(where: { $0.id == agent.id }),
                  latest.petLookId == agent.petLookId else {
                throw RuntimeFailure("This agent changed. Reopen Avatar Studio.")
            }
            latest.petLookId = look
            _ = try await directory.request(.saveAgentProfile(latest, expectedMemory: latest.memory), on: machine)
        }
    }

    @MainActor public func artworkSource(previewRow: Int? = nil) -> AgentAvatarSource? {
        guard let revision = agent.avatarRevision, agent.petLookId != nil else { return nil }
        let key = AgentKey(provider: "runtime", account: machineID, id: agent.id.uuidString)
        let canLoad = isConnected && sharesArtwork
        return AgentAvatarSource(key: key, revision: "\(revision)|\(previewRow ?? -1)|\(canLoad)",
                                 fallback: .symbol(agent.symbol ?? AgentProfile.defaultSymbol)) { pose in
            let image = try await RuntimeArtworkCache.shared.image(machine: machineID, id: agent.id, revision: revision,
                                                                    canLoad: canLoad)
            if image.width == image.height { return .portrait(image) }
            let rows = image.height * 3 / image.width
            let row = switch pose {
            case .idle: 0
            case .working: 1
            case .waiting: 2
            case .celebrating: 6
            case .failed: 7
            }
            return .atlas(image, columns: 3, rows: rows, row: previewRow ?? row, count: 3,
                          interval: pose == .idle ? 0.24 : 0.12)
        }
    }
}

/// The hub, header and transcript often request the same image in one frame.
@MainActor
private final class RuntimeArtworkCache {
    static let shared = RuntimeArtworkCache()
    private let images = NSCache<NSString, CGImage>()
    private var pending = [String: Task<CGImage, Error>]()

    init() { images.countLimit = 100 }

    func image(machine: String, id: UUID, revision: UUID, canLoad: Bool) async throws -> CGImage {
        let key = "\(machine)/\(id)/\(revision)"
        if let image = images.object(forKey: key as NSString) { return image }
        guard canLoad else { throw RuntimeFailure("The runtime is offline.") }
        if let task = pending[key] { return try await task.value }
        let task = Task.detached(priority: .utility) {
            let reply = try await RemoteAgents.request(.agentArtwork(id, revision: revision), on: machine)
            guard let png = reply.data, RuntimeAvatarArtwork.accepts(png),
                  let source = CGImageSourceCreateWithData(png as CFData, nil),
                  CGImageSourceGetCount(source) == 1,
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
                throw RuntimeFailure("Invalid avatar image.")
            }
            return image
        }
        pending[key] = task
        defer { pending[key] = nil }
        let image = try await task.value
        images.setObject(image, forKey: key as NSString)
        return image
    }
}
