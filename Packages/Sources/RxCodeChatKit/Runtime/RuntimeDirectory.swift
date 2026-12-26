import Foundation
import Observation
import RuntimeProtocol
import RxMobilePairing

nonisolated struct ExecutionMachine: Codable, Identifiable, Sendable {
    let id: String
    let direct: URL?
    let relay: URL?
    var name: String
    var lastContact: Date?
    var sshHost: String?
    var sshPort: Int?
    var sshUser: String?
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
            callback.resume(
                throwing: URLError(
                    .networkConnectionLost,
                    userInfo: [NSLocalizedDescriptionKey: "The connection to \(machine.name) was lost. Try again."]))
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
                pending.removeValue(forKey: id)?.resume(
                    throwing: URLError(
                        .timedOut,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "\(machine.name) didn't respond in time. Check that it is online, then try again."
                        ]))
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

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.storage) {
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
            throw error
        }
        guard connections[machine.id] === connection else { throw CancellationError() }
        if let error = reply.error { throw RuntimeFailure(error) }
        routes[machine.id] = route
        if let status = reply.status { statuses[machine.id] = status }
        return reply
    }

    func refresh(_ machine: ExecutionMachine) async throws {
        let response = try await request(.status, on: machine)
        guard let status = response.status else { throw RuntimeFailure("Missing runtime status") }
        var updated = machine
        updated.name = status.name
        updated.lastContact = Date()
        machines.removeAll { $0.id == updated.id }
        machines.append(updated)
        machines.sort { $0.name < $1.name }
        UserDefaults.standard.set(try JSONEncoder().encode(machines), forKey: Self.storage)
    }

    func forget(_ machine: ExecutionMachine) async throws {
        let key = try identity(machine.id)
        _ = try await request(.revoke(key.id), on: machine)
        await connections.removeValue(forKey: machine.id)?.close()
        machines.removeAll { $0.id == machine.id }
        routes[machine.id] = nil
        statuses[machine.id] = nil
        UserDefaults.standard.set(try JSONEncoder().encode(machines), forKey: Self.storage)
    }
}
