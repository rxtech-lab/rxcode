import Foundation
import RuntimeProtocol

extension Runtime {
    // Keep the image out of the configuration rewritten on every mutation, and
    // outside the workspace and job mounts. Only the host assigns revisions.
    func avatarFile(_ revision: UUID) -> URL {
        root.appendingPathComponent("avatar-" + revision.uuidString + ".png")
    }

    func saveProfile(_ draft: RuntimeAgent, artwork: Data?) throws -> RuntimeAgent {
        let old = state.agents[draft.id]
        var profile = draft
        if let baseline = draft.avatarBaseline {
            guard let old else { throw RuntimeFailure("This agent is no longer available.") }
            if draft.petLookId == baseline.look && artwork == nil {
                // Saving an unrelated field must not roll back a newer look from another device.
                profile.petLookId = old.petLookId
            } else if old.petLookId != baseline.look || old.avatarRevision != baseline.revision {
                throw RuntimeFailure("The avatar changed on another device. Reopen the agent editor.")
            }
            profile.avatarBaseline = nil
        }
        if let look = profile.petLookId,
           look.range(of: #"\A[A-Za-z0-9_-]{1,128}\z"#, options: .regularExpression) == nil {
            throw RuntimeFailure("Invalid agent profile")
        }
        profile.avatarRevision = old?.petLookId == profile.petLookId ? old?.avatarRevision : nil
        if let artwork {
            guard profile.petLookId != nil, RuntimeAvatarArtwork.accepts(artwork) else {
                throw RuntimeFailure("Invalid avatar artwork")
            }
            let revision = UUID()
            try artwork.write(to: avatarFile(revision), options: .withoutOverwriting)
            profile.avatarRevision = revision
        }
        var next = state
        next.agents[profile.id] = profile
        do {
            try commit(next)
        } catch {
            if let revision = profile.avatarRevision, revision != old?.avatarRevision {
                try? FileManager.default.removeItem(at: avatarFile(revision))
            }
            throw error
        }
        if let previous = old?.avatarRevision, previous != profile.avatarRevision {
            try? FileManager.default.removeItem(at: avatarFile(previous))
        }
        return profile
    }
}
