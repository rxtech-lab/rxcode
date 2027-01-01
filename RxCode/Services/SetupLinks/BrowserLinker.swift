import CryptoKit
import Foundation
import Observation
import RxCodeChatKit
import RxCodeSync

/// A browser's request, as Flowcy recorded it for the signed-in account.
nonisolated struct BrowserLinkRequest: Decodable, Equatable {
    let clientKey: String
    let browser: String
    let answered: Bool
}

nonisolated struct BrowserLinkFailure: LocalizedError, Equatable {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Pairs the browser that opened a setup link with the selected computer.
///
/// The link itself proves nothing, since any page can open one. Flowcy has to confirm
/// that the signed-in account made the request with the same browser key. The pairing
/// link then travels through Flowcy encrypted for that key only.
@MainActor @Observable
final class BrowserLinker {
    enum Phase: Equatable {
        case checking
        case choosing(browser: String)
        case linking
        case done(computer: String)
        case failed(String)
    }

    private(set) var phase = Phase.checking
    @ObservationIgnored private let client: String
    @ObservationIgnored private let read: () async throws -> BrowserLinkRequest
    @ObservationIgnored private let link: (RemoteAgents.Machine?) async throws -> String

    /// - Parameter link: Pairs the browser and returns the computer's name.
    init(client: String, read: @escaping () async throws -> BrowserLinkRequest, link: @escaping (RemoteAgents.Machine?) async throws -> String) {
        self.client = client
        self.read = read
        self.link = link
    }

    func check() async {
        phase = .checking
        do {
            let request = try await read()
            guard request.clientKey == client else {
                throw BrowserLinkFailure(String(localized: "This link doesn’t match the browser that asked. Start again from Flowcy in your browser."))
            }
            guard !request.answered else {
                throw BrowserLinkFailure(String(localized: "This link was already used. Start again from Flowcy in your browser."))
            }
            phase = .choosing(browser: request.browser)
        } catch { fail(error) }
    }

    func connect(to machine: RemoteAgents.Machine? = nil) async {
        guard case .choosing = phase else { return }
        phase = .linking
        do { phase = .done(computer: try await link(machine)) } catch { fail(error) }
    }

    private func fail(_ error: Error) {
        guard !Task.isCancelled, !(error is CancellationError) else { return }
        phase = .failed(error.localizedDescription)
    }
}

extension BrowserLinker {
    convenience init(request: UUID, client: String, autopilot: AutopilotService, sync: MobileSyncService, manageAgents: Bool = false) {
        self.init(client: client, read: {
            do { return try await autopilot.browserLink(request) } catch { throw Self.explain(error) }
        }, link: { machine in
            let deliver: @MainActor (String) async throws -> Void = { link in
                let envelope = try Self.seal(link, for: client, identity: sync.identity)
                do { try await autopilot.answerBrowserLink(request, with: envelope) } catch { throw Self.explain(error) }
            }
            if let machine {
                try await RemoteAgents.pairBrowser(client, with: machine.id, manageAgents: manageAgents, deliver: deliver)
                return machine.name
            }
            try await sync.pairBrowser(client, deliver: deliver)
            return sync.localDeviceName
        })
    }

    nonisolated static func seal(_ link: String, for client: String, identity: DeviceIdentity) throws -> Envelope {
        guard let bytes = Data(hexString: client) else { throw SessionCrypto.CryptoError.invalidPubkeyLength }
        let sealed = try SessionCrypto.seal(
            plaintext: JSONEncoder().encode(link), sender: identity.privateKey, recipient: .init(rawRepresentation: bytes))
        return Envelope(to: client, from: identity.publicKeyHex, nonce: sealed.nonce, ct: sealed.ciphertext)
    }

    private nonisolated static func explain(_ error: Error) -> Error {
        switch error as? AutopilotService.ServiceError {
        case .notAuthenticated:
            BrowserLinkFailure(String(localized: "Sign in to Flowcy on this Mac, then try again."))
        case .apiError(404, _), .apiError(410, _):
            BrowserLinkFailure(String(localized: "This link has expired, or it belongs to another Flowcy account. Start again from Flowcy in your browser."))
        case .apiError(409, _):
            BrowserLinkFailure(String(localized: "This link was already used. Start again from Flowcy in your browser."))
        default: error
        }
    }
}

extension MobileSyncService {
    /// Pairs a browser whose key is already known, so its request needs no second approval.
    func pairBrowser(_ client: String, deliver: @MainActor (String) async throws -> Void) async throws {
        guard !isPairing else {
            throw BrowserLinkFailure(String(localized: "Finish or close the other pairing on this Mac first."))
        }
        let server = try await connectedRelay()
        try Task.checkCancellation()
        guard !isPairing else { throw BrowserLinkFailure(String(localized: "Another pairing is in progress.")) }
        guard let token = beginPairing(viaServer: server) else { throw URLError(.notConnectedToInternet) }
        do {
            try await deliver(token.qrString())
            while pairingToken == token && pendingPairing == nil {
                guard !token.isExpired else {
                    throw BrowserLinkFailure(String(localized: "Your browser didn’t answer. Keep the Flowcy page open, then try again."))
                }
                try await Task.sleep(for: .milliseconds(300))
            }
            try Task.checkCancellation()
            guard pairingToken == token, pendingPairing?.mobilePubkeyHex == client else {
                throw BrowserLinkFailure(String(localized: "A different device answered, so nothing was paired."))
            }
            try await acceptPendingPairing()
        } catch {
            // A newer pairing may have replaced this one.
            if pairingToken == token { cancelPairing() }
            throw error
        }
    }

    /// Uses a relay that is already on, or turns on the recommended one.
    private func connectedRelay() async throws -> SavedRelayServer {
        func connected() -> SavedRelayServer? {
            savedRelayServers.first { $0.isEnabled && relayConnectionStates[$0.id] == .connected }
        }
        if let server = connected() { return server }
        let presets = RelayPresetCatalog.shared.presets
        MobilePairingSetup(sync: self, presets: presets).connect(sync: self, presets: presets)
        for _ in 0..<40 {
            if let server = connected() { return server }
            try await Task.sleep(for: .milliseconds(300))
        }
        throw BrowserLinkFailure(String(localized: "This Mac couldn’t reach the relay server. Check your internet connection, then try again."))
    }
}
