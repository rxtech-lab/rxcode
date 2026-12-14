import Foundation
import RxCodeCore

@MainActor @Observable
final class AgentAppStore {
    private nonisolated struct Record: Codable, Sendable {
        var app: AgentApp
        let code: AgentAppCode
    }
    private nonisolated struct Library: Codable, Sendable {
        var records: [UUID: Record] = [:]
        var deleted = Set<UUID>()
    }

    private var library = Library()
    private var file: URL?
    private var timers: [UUID: Task<Void, Never>] = [:]
    private var workers: [UUID: Task<[String: JSONValue], Error>] = [:]
    private var failures: [UUID: Int] = [:]
    private var saving: Task<Void, Error>?
    private var broadcast: (() -> Void)?
    private(set) var storageError: String?
    var apps: [AgentApp] { library.records.values.map(\.app).sorted { $0.title < $1.title } }
    func code(_ id: UUID) -> AgentAppCode? { library.records[id]?.code }

    func load(from root: URL, broadcast: @escaping () -> Void) async {
        timers.values.forEach { $0.cancel() }
        workers.values.forEach { $0.cancel() }
        timers = [:]
        workers = [:]
        file = nil
        library = Library()
        let url = root.appendingPathComponent("agent-apps.json")
        self.broadcast = broadcast
        do {
            try await saving?.value
            library = try await Task.detached {
                guard FileManager.default.fileExists(atPath: url.path) else { return Library() }
                return try JSONDecoder().decode(Library.self, from: Data(contentsOf: url))
            }.value
            file = url
            for app in apps { schedule(app) }
        } catch { storageError = error.localizedDescription }
    }

    private func save() async throws {
        guard let file else { throw AgentAppError.unavailable }
        let previous = saving
        let snapshot = library
        let write = Task.detached {
            _ = await previous?.result
            try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
        }
        saving = write
        broadcast?()
        do { try await write.value; storageError = nil }
        catch { storageError = error.localizedDescription; throw error }
    }

    func inventory(owner: String) -> [JSONValue] {
        apps.filter { $0.owner == owner }.map { app in
            .object(["id": .string(app.id.uuidString), "title": .string(app.title),
                     "status": .string(app.status.rawValue), "power": .bool(code(app.id)?.power == true),
                     "interval": app.interval.map { .number(Double($0)) } ?? .null])
        }
    }

    func install(owner: String, title: String, spec: JSONUISpec, code: AgentAppCode) async throws {
        guard file != nil, !library.deleted.contains(code.id), library.records[code.id] == nil else { throw AgentAppError.stale }
        if let match = apps.first(where: {
            $0.owner == owner && $0.title.trimmingCharacters(in: .whitespacesAndNewlines)
                .localizedCaseInsensitiveCompare(title.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
        }) {
            throw IDEToolError.invalidArguments("App already exists. Reopen with app.id \(match.id.uuidString) or choose a distinct title for a different app.")
        }
        let app = try AgentApp(owner: owner, title: title, host: ProcessInfo.processInfo.hostName, spec: spec, code: code)
        library.records[app.id] = Record(app: app, code: code)
        try await save()
    }

    private func schedule(_ app: AgentApp) {
        timers.removeValue(forKey: app.id)?.cancel()
        guard app.status == .running, let interval = app.interval else { return }
        let delay = interval * (1 << min(5, failures[app.id] ?? 0))
        let wait = app.failure != nil ? Double(delay) : max(0, Double(delay) - (app.updated.map { Date().timeIntervalSince($0) } ?? 0))
        timers[app.id] = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(wait), clock: .continuous) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.timers[app.id] = nil
            try? await self.perform(.init(app, .invoke("refresh", app.inputs)))
        }
    }

    func review(_ command: AgentAppCommand) throws -> AgentAppCode {
        guard let record = library.records[command.id], record.app.owner == command.owner,
              record.app.revision == command.revision, record.app.status == .pending else {
            throw AgentAppError.stale
        }
        return record.code
    }

    func perform(_ command: AgentAppCommand, local: Bool = true) async throws {
        let id = command.id
        guard var record = library.records[id], record.app.owner == command.owner,
              record.app.revision == command.revision else { throw AgentAppError.stale }
        var app = record.app
        var activate = false
        switch command.action {
        case .delete:
            AgentAppWorker.discard(record.code)
            failures[id] = nil
            timers.removeValue(forKey: id)?.cancel()
            workers.removeValue(forKey: id)?.cancel()
            library.records[id] = nil
            library.deleted.insert(id)
            try await save()
            return
        case .stop where app.status == .running:
            AgentAppWorker.discard(record.code)
            workers.removeValue(forKey: id)?.cancel()
            if let inputs = command.frozenInputs {
                let accepted = app.spec.initialValues
                app.inputs = inputs.filter { accepted[$0.key] != nil }
                if (try? app.validate()) == nil { app.inputs = record.app.inputs }
            }
            app.status = .stopped
        case .approve where app.status == .pending:
            guard local || command.reviewedCode == record.code else { throw AgentAppError.invalid }
            app.status = .running
            activate = true
        case .resume where app.status == .stopped:
            app.status = .running
            activate = true
        case .interval(let seconds) where app.status == .running:
            guard seconds.map({ (15...86400).contains($0) }) ?? true else { throw AgentAppError.invalid }
            app.interval = seconds
        case .invoke(let name, let inputs) where app.status == .running:
            guard app.accepts(name), workers[id] == nil else { throw AgentAppError.stale }
            let accepted = app.spec.initialValues
            app.inputs = inputs.filter { accepted[$0.key] != nil }
            try app.validate()
            timers.removeValue(forKey: id)?.cancel()
            let work = Task { [code = record.code, app] in
                try await AgentAppWorker.execute(code, app: app, action: name)
            }
            workers[id] = work
            let result = await work.result
            guard library.records[id]?.app.revision == command.revision else { throw AgentAppError.stale }
            workers[id] = nil
            do {
                app.state.merge(try result.get()) { _, new in new }
                app.updated = Date()
                app.failure = nil
                try app.validate()
                failures[id] = 0
            } catch {
                app = record.app
                app.failure = String(error.localizedDescription.prefix(400))
                failures[id, default: 0] += 1
            }
        default: throw AgentAppError.invalid
        }
        workers.removeValue(forKey: id)?.cancel()
        app.revision = UUID()
        record.app = app
        library.records[id] = record
        timers.removeValue(forKey: id)?.cancel()
        try await save()
        guard library.records[id]?.app.revision == app.revision else { return }
        if activate {
            try await perform(.init(app, .invoke("refresh", app.inputs)))
        } else {
            schedule(app)
        }
    }
}
