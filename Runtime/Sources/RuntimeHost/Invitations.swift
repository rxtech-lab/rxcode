import Foundation
import RuntimeProtocol

extension Runtime {
    /// Runs the steps of `rxcode pair` for a device that can already grant access.
    func invite(_ action: RuntimeInvite, from device: String) throws -> RuntimeReply {
        var reply = RuntimeReply()
        switch action {
        case .open(let direct, let relay):
            // A closed app can leave its invitation behind. Never replace someone else's.
            if inviter == device { closeInvitation() }
            let token = try invite(direct: direct, relay: relay)
            inviter = device
            do { reply.invitation = try RuntimeInvitation.parse(token.link()) } catch {
                closeInvitation()
                throw error
            }
        case .poll(let id):
            try requireInvitation(id, from: device)
            reply.code = pending(id)
        case .confirm(let id, let code), .confirmWithAgents(let id, let code):
            if accepted == id { return reply }
            try requireInvitation(id, from: device)
            var permissions = RuntimePermission.invited
            if case .confirmWithAgents = action { permissions.insert(.agents) }
            try confirm(id, code: code, permissions: permissions)
        case .cancel(let id):
            if inviter == device, invitation?.id == id { closeInvitation() }
        }
        return reply
    }

    private func requireInvitation(_ id: UUID, from device: String) throws {
        guard inviter == device, invitation?.id == id else {
            throw RuntimeFailure("This invitation is no longer active. Create a new code.")
        }
    }

    private func closeInvitation() {
        invitation = nil
        candidate = nil
        inviter = nil
    }
}
