import CryptoKit
import Foundation
import RxCodeCore
import os

extension MCPService {
    /// Agents share only the server's descriptors. Access is checked against the
    /// current agent and project before returning any metadata or running a call.
    struct Catalog {
        struct Key: Hashable, Sendable {
            let id: UUID
            let project: String?
        }

        struct Snapshot: Codable, Sendable {
            let fingerprint: String
            let updated: Date
            let serverName: String?
            let version: String?
            let tools: [JSONValue]
        }

        struct Entry: Sendable {
            let record: MCPServerRecord
            let fingerprint: String
            var snapshot: Snapshot?
            var error: String?
            var needsAuth = false
            var failures = 0
            var nextRefresh: Date = .distantPast

            var probe: MCPProbeResult {
                let tools = snapshot?.tools.compactMap { item -> MCPTool? in
                    guard let name = item["name"]?.stringValue else { return nil }
                    return MCPTool(name: name, description: item["description"]?.stringValue,
                                   inputSchema: item["inputSchema"], outputSchema: item["outputSchema"])
                } ?? []
                return MCPProbeResult(ok: error == nil && snapshot != nil, serverName: snapshot?.serverName,
                                      serverVersion: snapshot?.version, tools: tools, error: error,
                                      requiresAuthentication: needsAuth)
            }

            var stale: Bool { error != nil || nextRefresh <= Date() }
        }

        struct Job {
            let id = UUID()
            var worker: Task<Void, Never>?
            var timeout: Task<Void, Never>?
            var waiters: [CheckedContinuation<Entry?, Never>] = []
        }

        var entries: [Key: Entry] = [:]
        var jobs: [Key: Job] = [:]
        var pending: [Key] = []
        var running = 0
    }

    private func catalogURL(_ key: Catalog.Key) -> URL {
        let pathHash = SHA256.hash(data: Data((key.project ?? "").utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return baseURL.appendingPathComponent("MCPToolCatalog", isDirectory: true)
            .appendingPathComponent("\(key.id)-\(pathHash).json")
    }

    private func fingerprint(_ server: MCPServerRecord) async throws -> String {
        var definition = server
        // Agent switches are checked separately and never affect server credentials.
        definition.disabledAgentIDs = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var data = try encoder.encode(definition)
        if let account = server.oauthAccount {
            data.append(contentsOf: try await oauth.catalogIdentity(for: account).utf8)
        }
        if let key = server.bearerTokenEnvVar {
            let env = await claudeService.resolvedEnvironment()
            data.append(contentsOf: (env[key] ?? "").utf8)
        }
        return Data(SHA256.hash(data: data)).base64EncodedString()
    }

    private func refreshDate(_ snapshot: Catalog.Snapshot, key: Catalog.Key) -> Date {
        // Spread refreshes across ten minutes to avoid a burst after launch.
        snapshot.updated.addingTimeInterval(85 * 60 + Double(key.id.uuid.0) / 255 * 600)
    }

    func invalidateChangedCatalogs(_ records: [MCPServerRecord]) {
        for (key, entry) in catalog.entries where !records.contains(entry.record) {
            discardCatalog(key)
        }
        drainCatalog()
    }

    private func discardCatalog(_ key: Catalog.Key) {
        catalog.entries[key] = nil
        catalog.pending.removeAll { $0 == key }
        if let job = catalog.jobs.removeValue(forKey: key) {
            if let worker = job.worker { worker.cancel(); catalog.running -= 1 }
            job.timeout?.cancel()
            for waiter in job.waiters { waiter.resume(returning: nil) }
        }
        try? FileManager.default.removeItem(at: catalogURL(key))
    }

    enum CatalogRequest {
        case cached, background, scheduled, targeted, force
    }

    /// Only an explicit lookup or Settings refresh waits for a server. A broad
    /// search immediately returns the current snapshot, including pending state.
    func catalogEntry(_ server: MCPServerRecord, project: String?, request: CatalogRequest) async -> Catalog.Entry? {
        guard let id = server.stableID, server.isEnabled(for: project) else { return nil }
        let key = Catalog.Key(id: id, project: project)
        guard let identity = try? await fingerprint(server),
              (try? loadConfig().servers.contains(server)) == true else { return nil }
        if let existing = catalog.entries[key], existing.fingerprint != identity || existing.record != server {
            discardCatalog(key)
            drainCatalog()
        }
        if catalog.entries[key] == nil {
            var entry = Catalog.Entry(record: server, fingerprint: identity)
            if let data = try? Data(contentsOf: catalogURL(key)),
               let saved = try? JSONDecoder().decode(Catalog.Snapshot.self, from: data),
               saved.fingerprint == identity, saved.updated <= Date() {
                entry.snapshot = saved
                entry.nextRefresh = refreshDate(saved, key: key)
            }
            catalog.entries[key] = entry
        }
        guard let entry = catalog.entries[key], request != .cached,
              request == .force || entry.nextRefresh <= Date() else { return catalog.entries[key] }

        if catalog.jobs[key] == nil {
            catalog.jobs[key] = Catalog.Job()
            catalog.pending.append(key)
        }
        if request == .targeted || request == .force, let index = catalog.pending.firstIndex(of: key) {
            catalog.pending.remove(at: index)
            catalog.pending.insert(key, at: 0)
        }
        drainCatalog()
        if request == .background { return entry }
        return await withCheckedContinuation { waiter in
            catalog.jobs[key]?.waiters.append(waiter)
        }
    }

    private func drainCatalog() {
        while catalog.running < 2, !catalog.pending.isEmpty {
            let key = catalog.pending.removeFirst()
            guard let job = catalog.jobs[key], let entry = catalog.entries[key] else { continue }
            catalog.running += 1
            let jobID = job.id
            catalog.jobs[key]?.worker = Task {
                do {
                    let connection = try await appConnection(for: entry.record, projectPath: key.project, timeoutSeconds: 5)
                    let descriptors = try await connection.nativeToolDescriptors()
                    let info = await connection.serverInfo
                    try Task.checkCancellation()
                    let snapshot = Catalog.Snapshot(
                        fingerprint: entry.fingerprint, updated: Date(),
                        serverName: info?["name"]?.stringValue, version: info?["version"]?.stringValue,
                        tools: descriptors.compactMap(Self.catalogDescriptor)
                    )
                    await finishCatalog(key, jobID: jobID, snapshot: snapshot)
                } catch {
                    await finishCatalog(key, jobID: jobID, error: error)
                }
            }
            catalog.jobs[key]?.timeout = Task {
                do { try await Task.sleep(for: .seconds(12)) } catch { return }
                await finishCatalog(key, jobID: jobID, error: MCPError.probeTimeout)
            }
        }
    }

    /// Do not persist arbitrary server metadata, credentials or invocation results.
    private static func catalogDescriptor(_ descriptor: JSONValue) -> JSONValue? {
        guard let fields = descriptor.objectValue, fields["name"]?.stringValue != nil,
              fields["inputSchema"]?.objectValue != nil, permitsModelCall(descriptor) else { return nil }
        return .object(fields.filter { ["name", "description", "inputSchema", "outputSchema"].contains($0.key) })
    }

    private func finishCatalog(_ key: Catalog.Key, jobID: UUID, snapshot: Catalog.Snapshot? = nil, error: Error? = nil) async {
        guard catalog.jobs[key]?.id == jobID, var entry = catalog.entries[key] else { return }
        let identity = try? await fingerprint(entry.record)
        guard catalog.jobs[key]?.id == jobID else { return }
        defer { drainCatalog() }
        guard identity == entry.fingerprint, (try? loadConfig().servers.contains(entry.record)) == true else {
            discardCatalog(key)
            return
        }
        guard let job = catalog.jobs.removeValue(forKey: key) else { return }
        job.timeout?.cancel()
        if error != nil { job.worker?.cancel() }
        catalog.running -= 1
        let url = catalogURL(key)
        if let snapshot {
            entry.snapshot = snapshot
            entry.error = nil
            entry.needsAuth = false
            entry.failures = 0
            entry.nextRefresh = refreshDate(snapshot, key: key)
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
            } catch {
                routeLogger.warning("Could not save the MCP tool catalog")
            }
        } else {
            entry.needsAuth = error is MCPOAuthService.AuthError
            if entry.needsAuth {
                entry.snapshot = nil
                try? FileManager.default.removeItem(at: url)
            }
            entry.error = entry.needsAuth ? "Check authentication in MCP Settings." :
                (error as? MCPError)?.errorDescription ?? "Could not refresh the MCP tool catalog."
            entry.failures = min(6, entry.failures + 1)
            entry.nextRefresh = Date().addingTimeInterval(Double(60 << (entry.failures - 1)))
        }
        catalog.entries[key] = entry
        for waiter in job.waiters { waiter.resume(returning: entry) }
        await recordProbeResult(entry.probe, for: makeDetail(record: entry.record, projectPath: key.project))
    }

    func refreshOtherCatalogs(activeProject: String?) async {
        let due = catalog.entries.filter { key, entry in
            key.project != activeProject && entry.nextRefresh <= Date() && catalog.jobs[key] == nil
        }
        for (key, entry) in due {
            _ = await catalogEntry(entry.record, project: key.project, request: .background)
        }
    }

    func settingsCatalog(_ info: MCPServerInfo, request: CatalogRequest) async -> Catalog.Entry? {
        guard let server = try? loadConfig().servers.first(where: { $0.name == info.name }) else { return nil }
        return await catalogEntry(server, project: info.projectPath, request: request)
    }
}
