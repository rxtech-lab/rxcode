import Foundation
import RxCodeCore
import os

nonisolated struct RunDestination: Sendable, Equatable {
    let host: String
    let port: Int
    let executionID: UUID
    let generation: UUID
    let rewriteHost: Bool
}

nonisolated enum RunRouteLookup: Sendable {
    case unknown, inactive, active(RunDestination)
}

/// Synchronous revocation closes the window between pressing Stop and actor cleanup.
nonisolated final class RunLifetime: Sendable {
    let id: UUID
    private let cancelled = OSAllocatedUnfairLock(initialState: false)
    init(_ id: UUID) { self.id = id }
    var isActive: Bool { !cancelled.withLock { $0 } }
    func cancel() { cancelled.withLock { $0 = true } }
}

nonisolated struct RunEndpoint: Identifiable, Equatable, Sendable {
    let id: String
    let listener: RunListener
    let url: URL?
    let issue: String?

    var directURL: URL {
        URL(string: "http://\(listener.host.contains(":") ? "[\(listener.host)]" : listener.host):\(listener.port)")!
    }
}

nonisolated enum RunRemoval: Sendable {
    case project(UUID), profile(UUID, UUID), checkout(String)

    func matches(_ key: RunInstanceKey) -> Bool {
        switch self {
        case .project(let id): key.projectID == id
        case .profile(let project, let profile): key.projectID == project && key.profileID == profile
        case .checkout(let root): key.linkedRoot == root
        }
    }
}

/// One router across workspace windows. No PID, execution ID or destination is written to disk.
actor RunRouteRegistry {
    static let shared = RunRouteRegistry(file: AppSupport.bundleScopedURL.appendingPathComponent("run-routes.json"))

    private struct Storage: Codable {
        var version = 1
        var routerPort: Int?
        var assignments: [RunRouteKey: String] = [:]
        var retired: Set<String> = []
        var generations: [String: UInt64] = [:]
    }

    private struct Active {
        let destination: RunDestination
        let listener: RunListener
        let detector: RunServiceDetector
        let lifetime: RunLifetime
    }

    nonisolated let allocator = RunPortAllocator()
    private let file: URL
    private let tlsAuthority: RunRouteTLSAuthority
    private var storage: Storage?
    private var active: [String: Active] = [:]
    private var hostWarnings = Set<UUID>()
    private var proxy: RunRouteProxy?
    private var startup: Task<Int, Error>?
    private var stopping = false
    private var unsavedRemoval = false

    init(file: URL, tlsAuthority: RunRouteTLSAuthority = .shared) {
        self.file = file
        self.tlsAuthority = tlsAuthority
    }

    private func load() throws -> Storage {
        if let storage {
            if unsavedRemoval { try save(storage) }
            return storage
        }
        let saved: Storage
        do {
            saved = try JSONDecoder().decode(Storage.self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            saved = Storage()
        }
        guard saved.version == 1, saved.routerPort.map({ (1024...65535).contains($0) }) ?? true else {
            throw CocoaError(.fileReadCorruptFile)
        }
        storage = saved
        return saved
    }

    private func save(_ updated: Storage) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(updated).write(to: file, options: .atomic)
        storage = updated
        unsavedRemoval = false
    }

    func hostname(instance: RunInstanceKey, service: String, project: String, profile: String) throws -> String {
        var saved = try load()
        let generation = instance.linkedRoot.flatMap { saved.generations[$0] } ?? 0
        let key = RunRouteKey(instance: instance, checkoutGeneration: generation, serviceID: service)
        if let existing = saved.assignments[key] { return existing }
        let name = key.hostname(project: project, profile: profile, excluding: saved.retired.union(saved.assignments.values))
        saved.assignments[key] = name
        try save(saved)
        return name
    }

    var routerPort: Int { (try? load().routerPort) ?? 17890 }

    func restore() async {
        if (try? load().routerPort) != nil { _ = try? await startRouter() }
    }

    private func startRouter() async throws -> Int {
        guard !stopping else { throw CancellationError() }
        if let startup { return try await startup.value }
        if proxy != nil, let port = storage?.routerPort { return port }
        let preferred = try load().routerPort
        let job = Task { try await self.bind(savedPort: preferred) }
        startup = job
        defer { startup = nil }
        return try await job.value
    }

    private func bind(savedPort: Int?) async throws -> Int {
        // Never silently move an existing bookmark if another app holds its port.
        for port in savedPort.map({ [$0] }) ?? Array(17890...17910) {
            let router = RunRouteProxy(tlsAuthority: tlsAuthority, lookup: { [weak self] host in
                await self?.lookup(host) ?? .inactive
            }, rejectedHost: { [weak self] id in
                Task { await self?.warn(id) }
            })
            do {
                try await router.start(port: port)
            } catch {
                await router.shutdown()
                if savedPort != nil || port == 17910 { throw error }
                continue
            }
            do {
                if savedPort == nil {
                    var saved = try load()
                    saved.routerPort = port
                    try save(saved)
                }
                proxy = router
                return port
            } catch {
                await router.shutdown()
                throw error
            }
        }
        throw POSIXError(.EADDRINUSE)
    }

    private func warn(_ id: UUID) {
        if active.values.contains(where: { $0.lifetime.id == id }) { hostWarnings.insert(id) }
    }

    func hostRejected(_ id: UUID) -> Bool { hostWarnings.contains(id) }

    func lookup(_ host: String) async -> RunRouteLookup {
        guard let route = active[host] else {
            return storage?.assignments.values.contains(host) == true ? .inactive : .unknown
        }
        let owns = await route.detector.owns(route.listener)
        guard active[host]?.destination == route.destination else { return .inactive }
        guard owns, route.lifetime.isActive else {
            await disconnect(host)
            return .inactive
        }
        return .active(route.destination)
    }

    func publish(
        services: [String: RunListener], context: RunContext, project: String, profile: RunProfile,
        detector: RunServiceDetector, lifetime: RunLifetime
    ) async -> [RunEndpoint] {
        let id = context.executionID
        let stale = active.filter { $0.value.lifetime.id == id && !services.values.contains($0.value.listener) }
        for (host, route) in stale where active[host]?.destination == route.destination { await disconnect(host) }
        guard !services.isEmpty, lifetime.isActive else { return [] }
        let port: Int
        do {
            port = try await startRouter()
        } catch {
            let issue = error is CocoaError || error is DecodingError
                ? "Couldn’t save local addresses. Check the Flowcy data folder."
                : "Router port \(routerPort) is unavailable. Free the port and retry."
            return services.map { RunEndpoint(id: $0.key, listener: $0.value, url: nil, issue: issue) }
        }
        var result: [RunEndpoint] = []
        for (service, listener) in services.sorted(by: { $0.key < $1.key }) {
            guard lifetime.isActive, !stopping else { return [] }
            do {
                let name = try hostname(instance: context.key, service: service, project: project, profile: profile.name)
                if let old = active[name], old.listener != listener || old.lifetime.id != id {
                    await disconnect(name)
                }
                if active[name] == nil {
                    guard await detector.owns(listener), lifetime.isActive, !stopping, active[name] == nil else { continue }
                    let destination = RunDestination(host: listener.host, port: listener.port, executionID: id,
                                                     generation: UUID(), rewriteHost: profile.routing.rewriteHost)
                    active[name] = Active(destination: destination, listener: listener, detector: detector, lifetime: lifetime)
                }
                let scheme = profile.routing.useHTTPS ? "https" : "http"
                let url = URL(string: "\(scheme)://\(name):\(port)")
                result.append(RunEndpoint(id: service, listener: listener, url: url, issue: nil))
            } catch {
                result.append(RunEndpoint(id: service, listener: listener, url: nil,
                                          issue: "Couldn’t save this address. Check the Flowcy data folder."))
            }
        }
        return result
    }

    private func disconnect(_ host: String) async {
        if let old = active.removeValue(forKey: host) {
            await proxy?.disconnect(generation: old.destination.generation)
        }
    }

    func deactivate(_ execution: UUID) async {
        hostWarnings.remove(execution)
        for (host, route) in active where route.lifetime.id == execution && active[host]?.lifetime.id == execution {
            await disconnect(host)
        }
    }

    func retire(_ removal: RunRemoval) async throws {
        var saved = try load()
        let expired = saved.assignments.filter { removal.matches($0.key.instance) }
        for (key, name) in expired {
            saved.assignments.removeValue(forKey: key)
            saved.retired.insert(name)
            active[name]?.lifetime.cancel()
        }
        if case .checkout(let root) = removal { saved.generations[root, default: 0] += 1 }
        storage = saved
        unsavedRemoval = true
        for host in expired.values { await disconnect(host) }
        if let storage, unsavedRemoval { try save(storage) }
    }

    func shutdown() async {
        stopping = true
        _ = try? await startup?.value
        active.removeAll()
        await proxy?.shutdown()
        proxy = nil
    }
}
