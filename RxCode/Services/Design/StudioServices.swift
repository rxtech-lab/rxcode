import Foundation
import Synchronization

nonisolated struct StudioServiceScope: Hashable, Sendable {
    let root: URL
    let planID: UUID

    init(root: URL, planID: UUID) {
        self.root = root.standardizedFileURL
        self.planID = planID
    }

    var directory: URL { root.appending(path: "TestServices/\(planID)") }
}

extension Notification.Name {
    nonisolated static let studioEditorChanged = Notification.Name("StudioEditorChanged")
    nonisolated static let studioPreviewChanged = Notification.Name("StudioPreviewChanged")
}

nonisolated struct StudioServiceError: LocalizedError {
    let code: String
    let errorDescription: String?

    init(_ message: String, code: String = "failed") {
        self.code = code
        self.errorDescription = message
    }
}

actor StudioServices {
    static let shared = StudioServices()
    private var working: [StudioServiceScope: StudioEnvironment] = [:]

    func editor(for scope: StudioServiceScope) -> StudioEnvironment {
        if let environment = working[scope] { return environment }
        let environment = StudioEnvironment(scope: scope, directory: scope.directory)
        working[scope] = environment
        return environment
    }

    func launch(scope: StudioServiceScope, verification: Bool) async throws -> StudioPreviewSession {
        let source = editor(for: scope)
        let environment = verification
            ? StudioEnvironment(scope: scope, directory: scope.directory.appending(path: "Verification/\(UUID())"))
            : source
        let grant = StudioPreviewSession(environment: environment)
        do {
            try Task.checkCancellation()
            if verification { try await source.seed(environment) }
            try await environment.open()
            try Task.checkCancellation()
            return grant
        } catch {
            await grant.close()
            throw error
        }
    }

    func stopCache(for scope: StudioServiceScope) async {
        await working[scope]?.stopCache()
    }
}

/// An unforgeable launch capability held only by the preview host. The wire protocol
/// has no parameters for selecting a plan, directory, environment or authentication token.
nonisolated final class StudioPreviewSession: Sendable {
    private let environment: StudioEnvironment
    fileprivate let id = UUID()
    fileprivate let revoked = Mutex(false)

    fileprivate init(environment: StudioEnvironment) { self.environment = environment }

    func call(_ body: Data) async -> Data {
        do {
            guard body.count <= 2_097_152 else { throw StudioServiceError("Request too large.") }
            if let request = try JSONSerialization.jsonObject(with: body) as? [String: Any],
               request["op"] as? String == "containers.list" {
                guard !revoked.withLock({ $0 }) else { throw StudioServiceError("Preview closed.", code: "revoked") }
                return try await environment.endpoints()
            }
            return try await environment.execute(body, grant: self)
        } catch {
            let failure = error as? StudioServiceError
            return (try? JSONSerialization.data(withJSONObject: [
                "ok": false, "code": failure?.code ?? "failed",
                "error": failure?.localizedDescription ?? "The operation failed. Check Test Services."
            ])) ?? Data()
        }
    }

    func close() async {
        revoked.withLock { $0 = true }
        await environment.close(id)
    }

    func revoke() {
        let first = revoked.withLock { revoked in
            defer { revoked = true }
            return !revoked
        }
        if first { Task { [environment, id] in await environment.close(id) } }
    }

    deinit { revoke() }
}

/// One FIFO per environment. Admission, version check, mutation and publication are
/// synchronous on this queue. A reset cannot overtake an admitted write or admit a
/// later write while staging. Queued requests keep their caller's original version.
nonisolated final class StudioEnvironment: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.rxlab.studio.services", qos: .userInitiated)
    private let scope: StudioServiceScope
    let directory: URL
    private var disposable: Bool { directory != scope.directory }
    private var settings: URL { directory.appending(path: "enabled.json") }
    private var enabled: Set<String>?
    private var versions = [String: String]()
    private let database: StudioDatabase
    private let users: StudioTestUsers
    private let cache: StudioCache
    private var closed = false
    private static let reads: Set<String> = ["database.tables", "database.rows", "cache.get", "cache.scan", "users.current"]
    private static let writes: Set<String> = ["database.insert", "database.update", "database.delete",
                                             "cache.set", "cache.delete", "users.signIn", "users.signOut"]
    private static let resets: Set<String> = ["database.reset", "database.import", "cache.clear", "cache.reset", "users.reset"]
    private static let adminReads: Set<String> = ["users.list", "cache.status"]
    #if DEBUG
    let onAdmission = Mutex<(@Sendable (String) -> Void)?>(nil)
    #endif

    fileprivate init(scope: StudioServiceScope, directory: URL) {
        self.scope = scope
        self.directory = directory
        self.database = StudioDatabase(directory: directory)
        self.users = StudioTestUsers(directory: directory)
        self.cache = StudioCache(directory: directory, scope: directory == scope.directory ? scope : nil)
    }

    private func serialized<T: Sendable>(_ action: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try action() }) }
        }
    }

    private func load() throws {
        guard enabled == nil else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let services = FileManager.default.fileExists(atPath: settings.path)
            ? try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: settings)) : []
        enabled = services
        // Grants and pending editor operations are process-local. Fresh epochs also
        // reject requests left over from an earlier launch after a crash.
        for name in services { versions[name] = UUID().uuidString }
    }

    func open() async throws {
        try await serialized { [self] in
            try load()
            if versions["cache"] != nil { _ = try? cache.perform("cache.start", ["automatic": true]) }
        }
        if disposable { try await cache.waitForStartup() }
    }

    fileprivate func seed(_ destination: StudioEnvironment) async throws {
        try await serialized { [self] in
            try load()
            let url = destination.directory
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(enabled).write(to: url.appending(path: "enabled.json"), options: .atomic)
            if versions["database"] != nil { try database.seedVerification(in: url) }
            if versions["users"] != nil { try users.seedVerification(in: url) }
            if versions["cache"] != nil { try cache.seedVerification(in: url) }
        }
    }

    fileprivate func stopCache() async {
        _ = try? await serialized { [self] in
            if versions["cache"] != nil { _ = try cache.perform("cache.stop", [:]) }
        }
    }

    fileprivate func close(_ id: UUID) async {
        _ = try? await serialized { [self] in
            users.end(id)
            if disposable && !closed {
                closed = true
                if versions["cache"] != nil { _ = try? cache.perform("cache.stop", [:]) }
                try FileManager.default.removeItem(at: directory)
            }
        }
    }

    fileprivate func endpoints() async throws -> Data {
        if disposable { return try response([] as [String]) }
        return try await StudioContainers.shared.endpoints(scope)
    }

    func snapshot() async throws -> [String: String] {
        try await serialized { [self] in try load(); return versions }
    }

    func setEnabled(_ service: String, _ value: Bool) async throws {
        try await serialized { [self] in
            try load()
            guard ["database", "users", "cache"].contains(service), var updated = enabled,
                  updated.contains(service) != value else { return }
            if value { updated.insert(service) } else { updated.remove(service) }
            try JSONEncoder().encode(updated).write(to: settings, options: .atomic)
            enabled = updated
            versions[service] = value ? UUID().uuidString : nil
            if service == "users" { users.invalidateAll() }
            if service == "cache" { _ = try? cache.perform(value ? "cache.start" : "cache.stop", [:]) }
            publish(editor: true)
        }
    }

    private func publish(editor: Bool) {
        guard !disposable else { return }
        DispatchQueue.main.async { [scope] in
            NotificationCenter.default.post(name: editor ? .studioEditorChanged : .studioPreviewChanged, object: scope)
        }
    }

    func execute(_ request: Data, grant: StudioPreviewSession? = nil,
                 reportResetFailure: (@MainActor @Sendable (String) -> Void)? = nil) async throws -> Data {
        try await serialized { [self] in
            guard !closed, grant?.revoked.withLock({ $0 }) != true else {
                throw StudioServiceError("Preview closed.", code: "revoked")
            }
            try load()
            guard let message = try JSONSerialization.jsonObject(with: request) as? [String: Any],
                  let op = message["op"] as? String else { throw StudioServiceError("Invalid request.") }
            if op == "services" { return try response(versions) }
            let args = message["args"] as? [String: Any] ?? [:]
            let service = String(op.prefix(while: { $0 != "." }))
            let read = Self.reads.contains(op)
            if grant != nil && !read && !Self.writes.contains(op) {
                throw StudioServiceError("Operation unavailable to previews.", code: "forbidden")
            }
            guard let current = versions[service] else {
                throw StudioServiceError("Enable this service in Test Services.", code: "disabled")
            }
            let write = !read && !Self.adminReads.contains(op)
            if write && message["version"] as? String != current {
                throw StudioServiceError("The data has changed. Reload before saving.", code: "stale")
            }
            #if DEBUG
            onAdmission.withLock { $0 }?(op)
            #endif
            let result: Any
            do {
                switch service {
                case "database": result = try database.perform(op, args)
                case "cache": result = try cache.perform(op, args)
                case "users": result = try users.perform(op, args, session: grant?.id)
                default: throw StudioServiceError("Unknown service.")
                }
            } catch {
                if Self.resets.contains(op), let reportResetFailure {
                    // Keep admission closed until the editor has presented the error.
                    // The UI only ever awaits this background queue asynchronously.
                    let message = error.localizedDescription
                    DispatchQueue.main.sync { reportResetFailure(message) }
                }
                throw error
            }
            if Self.resets.contains(op) { versions[service] = UUID().uuidString }
            if write { publish(editor: grant == nil) }
            return try response(result)
        }
    }

    private func response(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["ok": true, "value": value])
    }
}
