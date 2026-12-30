import Foundation
import Observation
import RuntimeProtocol

/// Invites another device to a runtime through this device's own access.
/// Keeps a usable code on screen until a device scans it.
@MainActor @Observable
final class RuntimeInviter {
    enum Phase: Equatable {
        case loading
        case code(link: String, expires: Date)
        case approve(String)
        case done
        case failed(String)
    }

    private(set) var phase = Phase.loading
    private(set) var approving = false
    @ObservationIgnored private var invitation: UUID?
    @ObservationIgnored private let machine: ExecutionMachine
    @ObservationIgnored private let request: (RuntimeCommand) async throws -> RuntimeReply
    @ObservationIgnored private let pause: () async throws -> Void
    @ObservationIgnored private let now: () -> Date

    init(
        machine: ExecutionMachine,
        request: @escaping (RuntimeCommand) async throws -> RuntimeReply,
        pause: @escaping () async throws -> Void = { try await Task.sleep(for: .seconds(2)) },
        now: @escaping () -> Date = { Date() }
    ) {
        self.machine = machine
        self.request = request
        self.pause = pause
        self.now = now
    }

    /// Returns when a device has scanned the code, or creating one failed.
    func run() async {
        phase = .loading
        do {
            while true {
                let reply = try await request(.invite(.open(direct: machine.direct, relay: machine.relay)))
                guard let token = reply.invitation, token.runtime == machine.id else {
                    throw RuntimeFailure("The runtime didn't return an invitation.")
                }
                try Task.checkCancellation()
                invitation = token.id
                phase = .code(link: try token.link(displayName: machine.customName), expires: token.expires)
                while now() < token.expires {
                    try await pause()
                    do {
                        if let code = try await request(.invite(.poll(token.id))).code {
                            try Task.checkCancellation()
                            phase = .approve(code)
                            return
                        }
                    } catch is URLError {
                        // The code stays valid while the connection recovers.
                    }
                }
            }
        } catch {
            if !Task.isCancelled { phase = .failed(error.localizedDescription) }
        }
    }

    func approve(manageAgents: Bool = false) async {
        guard case .approve(let code) = phase, let invitation, !approving else { return }
        approving = true
        defer { approving = false }
        let command = RuntimeCommand.invite(manageAgents
            ? .confirmWithAgents(invitation, code: code) : .confirm(invitation, code: code))
        do {
            // The runtime accepts a repeated approval, so a lost reply is safe to retry.
            do { _ = try await request(command) } catch is URLError { _ = try await request(command) }
            self.invitation = nil
            phase = .done
        } catch { phase = .failed(error.localizedDescription) }
    }

    /// Makes an unused code worthless.
    func cancel() async {
        guard let id = invitation, !approving else { return }
        invitation = nil
        _ = try? await request(.invite(.cancel(id)))
    }
}
