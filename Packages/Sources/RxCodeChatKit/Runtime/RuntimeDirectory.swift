import Foundation
import Observation
import RuntimeProtocol
import RxMobilePairing
import RxCodeCore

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

/// History commands carry only a cursor or a run ID. Their caller knows
/// whether the open conversation is an agent chat or a project thread.
nonisolated enum RuntimeRequestScope {
    case standard, agentChat

    static var missingRelay: RuntimeFailure {
        RuntimeFailure(String(localized: "Agent Chat requires a relay. Enable the relay on this runtime and pair it again.", bundle: .module))
    }

    func requiresRelay(for command: RuntimeCommand) -> Bool {
        switch command {
        case .agentAttachment, .shareAgentFiles: return true
        case .submit(let message):
            // Also covers speech transcribed into a personal chat message.
            return message.workspace == nil && (self == .agentChat || message.agent != nil)
        case .conversations, .history, .runs, .fetch, .decide, .interrupt, .call, .terminal:
            return self == .agentChat
        default:
            return false
        }
    }
}

/// A separate relay address per runtime prevents a connection from evicting
/// the Mac's existing phone pairing or a different machine's live requests.
private actor RuntimeConnection {
    let machine: ExecutionMachine
    let key: RuntimeIdentity
    private var downloads = RuntimeDownloadRoutes()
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

    /// Ping the established socket without delaying a runtime command or
    /// including time spent running that command in the measurement.
    func measureRelay() async -> RelayMeasurement {
        guard let task = socket, task.state == .running else { return .init() }
        let region = (task.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Relay-Region")
        let (stream, continuation) = AsyncStream<Duration>.makeStream()
        let deadline = Task {
            try? await Task.sleep(for: .seconds(5))
            continuation.finish()
        }
        defer { deadline.cancel() }
        let start = ContinuousClock.now
        task.sendPing { error in
            if error == nil { continuation.yield(start.duration(to: .now)) }
            continuation.finish()
        }
        var iterator = stream.makeAsyncIterator()
        let elapsed = await iterator.next()
        guard socket === task, task.state == .running else { return .init() }
        return .init(region: region, elapsed: elapsed)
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

    func send(_ command: RuntimeCommand, relayOnly: Bool) async throws -> (RuntimeReply, String) {
        let result = try await exchange(command, relayOnly: relayOnly)
        if case .fileMetadata = command, result.0.error == nil, let info = result.0.fileMetadata {
            downloads.received(info, on: machine)
        }
        return result
    }

    private func exchange(_ command: RuntimeCommand, relayOnly: Bool) async throws -> (RuntimeReply, String) {
        try Task.checkCancellation()
        let id = UUID()
        let data = try JSONEncoder().encode(key.seal(command, to: machine.id, request: id))
        let timeout: TimeInterval
        switch command {
        case .shareAgentFiles, .docker(.action(.pull)): timeout = 180
        case .clone, .install, .fileMetadata: timeout = 50
        case .docker, .kubernetes: timeout = 30
        default: timeout = 6
        }
        if !relayOnly, let direct = downloads.endpoint(for: command, default: machine.direct) {
            var request = URLRequest(
                url: direct, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
            request.httpMethod = "POST"
            request.httpBody = data
            do {
                let session: URLSession
                if case .readRange = command {
                    session = RuntimeDownloadRoutes.session
                } else {
                    session = .shared
                }
                let (response, http) = try await session.data(for: request)
                guard (http as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                let packet = try decode(response)
                guard packet.id == id else { throw RuntimeFailure("Unexpected response") }
                return (packet.body, "Direct")
            } catch {
                try Task.checkCancellation()
                downloads.failed(command, at: direct)
            }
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

private extension RuntimeAgent {
    /// Only cache fields used by the directory. Instructions, personality and memory stay on the host.
    var contactSummary: RuntimeAgent {
        var summary = RuntimeAgent(id: id, name: name, instructions: "", provider: provider, model: model)
        summary.symbol = symbol
        summary.colorHex = colorHex
        summary.petLookId = petLookId
        summary.avatarRevision = avatarRevision
        summary.tone = tone
        return summary
    }
}

@MainActor @Observable
final class RuntimeDirectory {
    static let shared = RuntimeDirectory()
    private static let storage = "rxcode.executionMachines.v1"
    private(set) var machines: [ExecutionMachine] = []
    private(set) var statuses: [String: RuntimeStatus] = [:]
    private(set) var statusErrors: [String: String] = [:]
    private(set) var routes: [String: String] = [:]
    private(set) var agents: [String: [RuntimeAgent]] = [:]
    /// Keep offline rows separate from editable profiles, even after the status request succeeds.
    private(set) var restoredAgents: [String: [RuntimeAgent]] = [:]
    @ObservationIgnored private var agentRevisions: [String: Int] = [:]
    @ObservationIgnored private var connections: [String: RuntimeConnection] = [:]
    @ObservationIgnored let modelDiscovery = RuntimeModelDiscovery()

    let agentHistory: RuntimeAgentHistoryCache
    let identity: @MainActor (String) throws -> RuntimeIdentity
    private let defaults: UserDefaults
    private var readRevision = 0

    private func receiptsKey(_ machine: String) -> String { "rxcode.runtimeRead.\(machine)" }
    private func contactsKey(_ machine: String) -> String { "rxcode.runtimeContacts.v1.\(machine)" }

    // The runtime journal is immutable. Keep only submission IDs on this device,
    // separate from the timeline used for paging, updates and retries.
    private(set) var deletedPrompts: [String: Set<UUID>] = [:]
    private func deletedPromptsKey(_ machine: String) -> String { "rxcode.runtimeDeletedPrompts.\(machine)" }

    func deletePrompt(_ id: UUID, on machine: String) throws {
        guard statuses[machine]?.allows(.conversations) == true else {
            throw RuntimeFailure(String(localized: "Conversation unavailable.", bundle: .module))
        }
        guard deletedPrompts[machine, default: []].insert(id).inserted else { return }
        defaults.set(deletedPrompts[machine]?.map(\.uuidString), forKey: deletedPromptsKey(machine))
    }

    private func clearConversationState(on machine: String) {
        defaults.removeObject(forKey: receiptsKey(machine))
        defaults.removeObject(forKey: deletedPromptsKey(machine))
        deletedPrompts[machine] = nil
    }

    func isUnread(_ thread: RuntimeConversation, on machine: String) -> Bool {
        _ = readRevision
        return (defaults.dictionary(forKey: receiptsKey(machine))?[thread.id.uuidString] as? String)
            != thread.latest.id.uuidString + "/" + thread.latest.phase.rawValue
    }

    func markRead(_ turn: RuntimeRun, on machine: String) {
        guard statuses[machine]?.allows(.conversations) == true else { return }
        let key = receiptsKey(machine)
        var receipts = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        let id = (turn.conversationID ?? turn.id).uuidString
        let value = turn.id.uuidString + "/" + turn.phase.rawValue
        guard receipts[id] != value else { return }
        receipts[id] = value
        defaults.set(receipts, forKey: key)
        readRevision += 1
    }

    init(defaults: UserDefaults = .standard, agentHistory: RuntimeAgentHistoryCache = .shared,
         identity: @escaping @MainActor (String) throws -> RuntimeIdentity = RuntimeDirectory.keychainIdentity) {
        self.defaults = defaults
        self.agentHistory = agentHistory
        self.identity = identity
        if let data = defaults.data(forKey: Self.storage) {
            machines = (try? JSONDecoder().decode([ExecutionMachine].self, from: data)) ?? []
        }
        for machine in machines {
            if let ids = defaults.stringArray(forKey: deletedPromptsKey(machine.id)) {
                deletedPrompts[machine.id] = Set(ids.compactMap(UUID.init(uuidString:)))
            }
            if let data = defaults.data(forKey: contactsKey(machine.id)) {
                restoredAgents[machine.id] = try? JSONDecoder().decode([RuntimeAgent].self, from: data)
            }
        }
    }

    func measureRelay(for id: String) async -> RelayMeasurement {
        guard routes[id] == "Encrypted relay", let connection = connections[id] else { return .init() }
        let result = await connection.measureRelay()
        guard routes[id] == "Encrypted relay", connections[id] === connection else { return .init() }
        return result
    }

    private static func keychainIdentity(_ id: String) throws -> RuntimeIdentity {
        let device = try DeviceIdentity.loadOrCreate(service: "app.rxlab.rxcode.runtime." + id)
        return try RuntimeIdentity(privateBytes: device.privateKey.rawRepresentation)
    }

    func request(_ command: RuntimeCommand, on machine: ExecutionMachine,
                 scope: RuntimeRequestScope = .standard) async throws -> RuntimeReply {
        let relayOnly = scope.requiresRelay(for: command)
        if relayOnly && machine.relay == nil { throw RuntimeRequestScope.missingRelay }
        let connection: RuntimeConnection
        if let previous = connections[machine.id], previous.machine.relay == machine.relay,
           previous.machine.direct == machine.direct {
            connection = previous
        } else {
            // Pairing again can add a relay to an existing direct-only runtime.
            connection = try RuntimeConnection(machine: machine, key: identity(machine.id))
            let previous = connections.updateValue(connection, forKey: machine.id)
            await previous?.close()
        }
        let revision = agentRevisions[machine.id, default: 0]
        let reply: RuntimeReply
        let route: String
        do {
            (reply, route) = try await connection.send(transportCommand(command, on: machine), relayOnly: relayOnly)
        } catch {
            // A relay outage doesn't invalidate a working direct connection to the workspace.
            if !Task.isCancelled, !relayOnly || routes[machine.id] != "Direct" { routes[machine.id] = nil }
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
        if case .status = command {
            try applyStatusReply(reply, on: machine, route: route)
            return reply
        }
        if let access = reply.gitAccess { throw GitAccessRequired(access: access) }
        if let error = reply.error {
            if error == "Device is not paired" || error == "Device lacks permission" {
                statuses[machine.id] = nil
                clearAgents(on: machine)
                clearConversationState(on: machine.id)
            }
            throw RuntimeFailure(error)
        }
        routes[machine.id] = route
        if let status = reply.status { updateStatus(status, on: machine, route: route) }
        // A list fetched before an edit must not overwrite the accepted change.
        switch command {
        case .agents where revision == agentRevisions[machine.id, default: 0]:
            guard let list = reply.agents else { throw RuntimeFailure("Missing runtime agent list") }
            updateAgents(list, on: machine)
        case .saveAgent(let agent), .saveAgentProfile(let agent, _), .saveAgentWithArtwork(let agent, _, _):
            rememberAvatar(agent.petLookId, for: agent.id, on: machine)
            let others = (agents[machine.id] ?? []).filter { $0.id != agent.id }
            let accepted = reply.agents?.first { $0.id == agent.id } ?? agent
            updateAgents(others + [accepted], on: machine, changedID: agent.id)
        case .saveAgentLook(let id, _, _, _, _):
            guard let accepted = reply.agents?.first(where: { $0.id == id }) else {
                throw RuntimeFailure("The runtime did not confirm the new avatar.")
            }
            let others = (agents[machine.id] ?? []).filter { $0.id != id }
            updateAgents(others + [accepted], on: machine, changedID: id)
        case .saveAgentMemory(let id, _, _):
            if let saved = reply.agents?.first(where: { $0.id == id }),
               var profiles = agents[machine.id], let index = profiles.firstIndex(where: { $0.id == id }) {
                profiles[index].memory = saved.memory
                updateAgents(profiles, on: machine, changedID: id)
            }
        case .removeAgent(let id):
            rememberAvatar(nil, for: id, on: machine)
            updateAgents((agents[machine.id] ?? []).filter { $0.id != id }, on: machine, changedID: id)
        default: break
        }
        return reply
    }

    /// A rejected status request can mean the pairing was revoked. A transport
    /// failure alone leaves the directory available offline.
    func applyStatusReply(_ reply: RuntimeReply, on machine: ExecutionMachine, route: String) throws {
        guard let status = reply.status, reply.error == nil else {
            let reason = reply.error ?? "Missing runtime status"
            statusErrors[machine.id] = reason
            statuses[machine.id] = nil
            routes[machine.id] = nil
            clearAgents(on: machine)
            clearConversationState(on: machine.id)
            throw RuntimeFailure(reason)
        }
        updateStatus(status, on: machine, route: route)
    }

    private func clearAgents(on machine: ExecutionMachine) {
        agentRevisions[machine.id, default: 0] += 1
        agents[machine.id] = nil
        restoredAgents[machine.id] = nil
        agentHistory.remove(machine: machine.id)
        defaults.removeObject(forKey: contactsKey(machine.id))
    }

    func updateStatus(_ status: RuntimeStatus, on machine: ExecutionMachine, route: String) {
        statusErrors[machine.id] = nil
        statuses[machine.id] = status
        routes[machine.id] = route
        if !status.allows(.agents) { clearAgents(on: machine) }
        if !status.allows(.conversations) {
            agentHistory.remove(machine: machine.id)
            clearConversationState(on: machine.id)
        }
    }

    // Older servers discard avatar IDs. Keep the choice on this device only after
    // the server accepts the edit, scoped to the host even for copied profiles.
    private func avatarKey(_ machine: ExecutionMachine) -> String {
        "rxcode.runtimeAgentLooks.\(machine.id)"
    }

    func transportCommand(_ command: RuntimeCommand, on machine: ExecutionMachine) -> RuntimeCommand {
        switch command {
        case .saveAgent(var agent), .saveAgentProfile(var agent, _):
            let status = statuses[machine.id]
            if status?.allows(.agentAvatars) != true { agent.petLookId = nil }
            if case .saveAgentProfile(_, let expected) = command, status?.allows(.agentMemory) == true {
                return .saveAgentProfile(agent, expectedMemory: expected)
            }
            return .saveAgent(agent)
        default: return command
        }
    }

    func rememberAvatar(_ look: String?, for agent: UUID, on machine: ExecutionMachine) {
        guard statuses[machine.id]?.supports(.agentAvatars) != true else { return }
        let key = avatarKey(machine)
        var looks = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        looks[agent.uuidString] = look
        defaults.set(looks, forKey: key)
    }

    func updateAgents(_ values: [RuntimeAgent], on machine: ExecutionMachine, changedID: UUID? = nil) {
        guard statuses[machine.id]?.allows(.agents) == true else { return }
        agentRevisions[machine.id, default: 0] += 1
        var updated = values
        if statuses[machine.id]?.supports(.agentAvatars) != true,
           let looks = defaults.dictionary(forKey: avatarKey(machine)) as? [String: String] {
            for index in updated.indices {
                updated[index].petLookId = looks[updated[index].id.uuidString]
            }
        }
        updated.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        guard agents[machine.id] != updated || restoredAgents[machine.id] != nil else { return }
        let previous = (agents[machine.id] ?? []) + (restoredAgents[machine.id] ?? [])
        agents[machine.id] = updated

        // A save or delete can finish before the first full list. Keep other offline rows until then.
        if let changedID {
            restoredAgents[machine.id]?.removeAll { $0.id == changedID }
        } else {
            restoredAgents[machine.id] = nil
        }
        let summaries = updated.map(\.contactSummary) + (restoredAgents[machine.id] ?? [])
        let remaining = Set(summaries.map(\.id))
        for old in previous where !remaining.contains(old.id) {
            agentHistory.remove(machine: machine.id, agent: old.id)
        }
        let key = contactsKey(machine.id)
        if summaries.isEmpty {
            defaults.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(summaries) {
            defaults.set(data, forKey: key)
        }
    }

    func refreshAgents(_ machine: ExecutionMachine) async throws {
        try await refresh(machine)
        guard statuses[machine.id]?.allows(.agents) == true else { return }
        _ = try await request(.agents, on: machine)
    }

    func refresh(_ machine: ExecutionMachine, pairingName: String? = nil) async throws {
        let response = try await request(.status, on: machine)
        guard let status = response.status else { throw RuntimeFailure("Missing runtime status") }
        try recordContact(with: machine, hostName: status.name, pairingName: pairingName)
    }

    func recordContact(with machine: ExecutionMachine, hostName: String, pairingName: String? = nil) throws {
        var updated = machine
        // A refresh can finish after a rename or reset, even during pairing.
        if let existing = machines.first(where: { $0.id == machine.id }) {
            updated.customName = existing.customName
        } else {
            updated.customName = pairingName == hostName ? nil : pairingName
        }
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
        modelDiscovery.cancel(on: machine.id)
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
        statusErrors[machine.id] = nil
        clearAgents(on: machine)
        agentRevisions[machine.id] = nil
        defaults.removeObject(forKey: avatarKey(machine))
        clearConversationState(on: machine.id)
        defaults.set(try JSONEncoder().encode(machines), forKey: Self.storage)
    }
}
