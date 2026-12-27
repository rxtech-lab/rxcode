import Foundation
import Observation
import RuntimeProtocol
import RxMobilePairing

nonisolated struct ExecutionMachine: Codable, Identifiable, Sendable {
    let id: String
    let direct: URL?
    let relay: URL?
    var hostName: String
    var customName: String?
    var name: String { customName ?? hostName }
    var lastContact: Date?
    var sshHost: String?
    var sshPort: Int?
    var sshUser: String?

    private enum CodingKeys: String, CodingKey {
        case id, direct, relay, hostName = "name", customName, lastContact, sshHost, sshPort, sshUser
    }

    init(
        id: String, direct: URL?, relay: URL?, name: String, lastContact: Date? = nil,
        sshHost: String? = nil, sshPort: Int? = nil, sshUser: String? = nil
    ) {
        self.id = id
        self.direct = direct
        self.relay = relay
        hostName = name
        self.lastContact = lastContact
        self.sshHost = sshHost
        self.sshPort = sshPort
        self.sshUser = sshUser
    }

    #if os(macOS)
        var sshPasswordAccount: String? {
            guard let sshHost else { return nil }
            return SSHConnection.passwordAccount(host: sshHost, port: sshPort, user: sshUser)
        }
    #endif
}

/// The Git host refused the runtime, so cloning needs a sign-in first.
nonisolated struct GitAccessRequired: LocalizedError {
    let access: RuntimeGitAccess
    var errorDescription: String? { "\(access.host) refused access to this repository." }
}

/// A separate relay address per runtime prevents a connection from evicting
/// the Mac's existing phone pairing or a different machine's live requests.
private actor RuntimeConnection {
    let machine: ExecutionMachine
    let key: RuntimeIdentity
    private var socket: URLSessionWebSocketTask?
    private var pending: [UUID: CheckedContinuation<RuntimeReply, Error>] = [:]
    init(machine: ExecutionMachine, key: RuntimeIdentity) {
        self.machine = machine
        self.key = key
    }

    private func relaySocket(_ relay: URL) -> URLSessionWebSocketTask {
        if let socket { return socket }
        let task = URLSession.shared.webSocketTask(
            with: relay.appending(queryItems: [URLQueryItem(name: "pubkey", value: key.id)]))
        task.maximumMessageSize = 10 * 1024 * 1024
        socket = task
        task.resume()
        Task {
            do {
                while socket === task {
                    let message = try await task.receive()
                    let data: Data
                    switch message {
                    case .data(let bytes): data = bytes
                    case .string(let text): data = Data(text.utf8)
                    @unknown default: continue
                    }
                    guard let packet = try? decode(data) else { continue }
                    pending.removeValue(forKey: packet.id)?.resume(returning: packet.body)
                }
            } catch { if socket === task { close() } }
        }
        return task
    }

    func close() {
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        let requests = pending
        pending.removeAll()
        for callback in requests.values {
            callback.resume(throwing: URLError(.networkConnectionLost))
        }
    }

    private func decode(_ data: Data) throws -> RuntimePacket<RuntimeReply> {
        let envelope = try JSONDecoder().decode(RuntimeEnvelope.self, from: data)
        guard envelope.from == machine.id else { throw RuntimeFailure("Unexpected runtime identity") }
        return try key.open(envelope, as: RuntimeReply.self)
    }

    func send(_ command: RuntimeCommand) async throws -> (RuntimeReply, String) {
        let id = UUID()
        let data = try JSONEncoder().encode(key.seal(command, to: machine.id, request: id))
        let timeout: TimeInterval
        switch command {
        case .clone, .install: timeout = 50
        default: timeout = 6
        }
        if let direct = machine.direct {
            var request = URLRequest(
                url: direct, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
            request.httpMethod = "POST"
            request.httpBody = data
            do {
                let response = try await URLSession.shared.data(for: request).0
                let packet = try decode(response)
                guard packet.id == id else { throw RuntimeFailure("Unexpected response") }
                return (packet.body, "Direct")
            } catch { try Task.checkCancellation() }
        }
        guard let relay = machine.relay else { throw URLError(.cannotConnectToHost) }
        let task = relaySocket(relay)
        let reply: RuntimeReply = try await withCheckedThrowingContinuation { callback in
            pending[id] = callback
            Task {
                do { try await task.send(.data(data)) } catch {
                    if socket === task { close() }
                    return
                }
                try? await Task.sleep(for: .seconds(timeout))
                pending.removeValue(forKey: id)?.resume(throwing: URLError(.timedOut))
            }
        }
        return (reply, "Encrypted relay")
    }
}

@MainActor @Observable
final class RuntimeDirectory {
    static let shared = RuntimeDirectory()
    private static let storage = "rxcode.executionMachines.v1"
    private(set) var machines: [ExecutionMachine] = []
    private(set) var statuses: [String: RuntimeStatus] = [:]
    private(set) var routes: [String: String] = [:]
    @ObservationIgnored private var connections: [String: RuntimeConnection] = [:]

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storage) {
            machines = (try? JSONDecoder().decode([ExecutionMachine].self, from: data)) ?? []
        }
    }

    func identity(_ id: String) throws -> RuntimeIdentity {
        let device = try DeviceIdentity.loadOrCreate(service: "app.rxlab.rxcode.runtime." + id)
        return try RuntimeIdentity(privateBytes: device.privateKey.rawRepresentation)
    }

    func request(_ command: RuntimeCommand, on machine: ExecutionMachine) async throws -> RuntimeReply {
        let connection: RuntimeConnection
        if let previous = connections[machine.id] {
            connection = previous
        } else {
            connection = try RuntimeConnection(machine: machine, key: identity(machine.id))
            connections[machine.id] = connection
        }
        let reply: RuntimeReply
        let route: String
        do { (reply, route) = try await connection.send(command) } catch {
            if !Task.isCancelled { routes[machine.id] = nil }
            // The cached connection may predate a rename.
            guard let failure = error as? URLError else { throw error }
            let name = machines.first { $0.id == machine.id }?.name ?? machine.name
            let message: String
            switch failure.code {
            case .networkConnectionLost:
                message = "The connection to \(name) was lost. Try again."
            case .timedOut:
                message = "\(name) didn't respond in time. Check that it is online, then try again."
            default: throw error
            }
            throw URLError(failure.code, userInfo: [NSLocalizedDescriptionKey: message])
        }
        guard connections[machine.id] === connection else { throw CancellationError() }
        if let access = reply.gitAccess { throw GitAccessRequired(access: access) }
        if let error = reply.error { throw RuntimeFailure(error) }
        routes[machine.id] = route
        if let status = reply.status { statuses[machine.id] = status }
        return reply
    }

    func refresh(_ machine: ExecutionMachine) async throws {
        let response = try await request(.status, on: machine)
        guard let status = response.status else { throw RuntimeFailure("Missing runtime status") }
        try recordContact(with: machine, hostName: status.name)
    }

    func recordContact(with machine: ExecutionMachine, hostName: String) throws {
        var updated = machine
        // A refresh can finish after a rename or reset, even during pairing.
        updated.customName = machines.first { $0.id == machine.id }?.customName
        updated.hostName = hostName
        updated.lastContact = Date()
        try save(updated)
    }

    func rename(_ id: String, to name: String) throws {
        guard var machine = machines.first(where: { $0.id == id }) else {
            throw RuntimeFailure("This runtime is no longer paired.")
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RuntimeFailure("Enter a runtime name.") }
        machine.customName = trimmed == machine.hostName ? nil : trimmed
        try save(machine)
    }

    private func save(_ machine: ExecutionMachine) throws {
        var updated = machines.filter { $0.id != machine.id }
        updated.append(machine)
        updated.sort { $0.name < $1.name }
        defaults.set(try JSONEncoder().encode(updated), forKey: Self.storage)
        machines = updated
    }

    func forget(_ machine: ExecutionMachine) async throws {
        let key = try identity(machine.id)
        _ = try await request(.revoke(key.id), on: machine)
        await connections.removeValue(forKey: machine.id)?.close()
        machines.removeAll { $0.id == machine.id }
        #if os(macOS)
            if let account = machine.sshPasswordAccount,
                !machines.contains(where: { $0.sshPasswordAccount == account })
            {
                KeychainSSHPasswordStore.shared.delete(for: account)
            }
        #endif
        routes[machine.id] = nil
        statuses[machine.id] = nil
        defaults.set(try JSONEncoder().encode(machines), forKey: Self.storage)
    }
}
