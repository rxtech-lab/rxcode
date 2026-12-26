import Foundation
import RxCodeCore
import os

/// Keep concurrent scans on one transport. A changed executable gets a new
/// connection. Suspended requests keep the old one alive until they finish.
actor FlowcyLintRunner {
    static let shared = FlowcyLintRunner()
    private let installation: FlowcyLintInstallation
    private let executable: (@Sendable () async throws -> URL)?
    private var connection: LintConnection?

    init(installation: FlowcyLintInstallation = .shared, executable: (@Sendable () async throws -> URL)? = nil) {
        self.installation = installation
        self.executable = executable
    }

    private var activeRequests = 0
    private var removing = false

    func removeInstallation() async throws {
        guard !removing, activeRequests == 0 else {
            throw LintRunnerError(message: "Flowcy Lint is in use. Finish or cancel the current check and try again.")
        }
        removing = true
        defer { removing = false }
        connection = nil
        try await installation.remove()
    }

    // Count requests across connection replacements. An older scan may still need its helper.
    private func withConnection<T: Sendable>(
        _ operation: (LintConnection) async throws -> T
    ) async throws -> T {
        guard !removing else { throw LintRunnerError(message: "Flowcy Lint is being removed.") }
        activeRequests += 1
        defer { activeRequests -= 1 }
        return try await operation(current())
    }

    private func current() async throws -> LintConnection {
        let url: URL
        if let executable { url = try await executable() }
        else { url = try await installation.executable() }
        if let connection, connection.executable == url { return connection }
        let connection = LintConnection(executable: url)
        self.connection = connection
        return connection
    }

    func policy(
        root: String, scope: String = "project", projectOnly: Bool = false,
        draft: [String: JSONValue]? = nil, saving revision: String? = nil
    ) async throws -> LintPolicy {
        var params: [String: JSONValue] = [
            "root": .string(root), "scope": .string(scope), "projectOnly": .bool(projectOnly)
        ]
        if let draft { params["draft"] = .object(draft) }
        if let revision { params["revision"] = .string(revision) }
        let method = revision == nil ? (draft == nil ? "policy" : "validate") : "save"
        return try await withConnection { try await $0.request(method, params) }
    }

    /// The runner owns YAML conversion so all editors agree on scalar types.
    func source(for draft: [String: JSONValue]) async throws -> LintPolicySource {
        do {
            let text: String = try await withConnection {
                try await $0.request("policy/format", ["draft": .object(draft)])
            }
            return LintPolicySource(format: .yaml, text: text)
        } catch let error as LintRunnerError where error.code == -32601 {
            // Older runners understand JSON only. Surface all other errors.
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            return try LintPolicySource(format: .json, text: String(decoding: encoder.encode(draft), as: UTF8.self))
        }
    }

    func parse(_ source: LintPolicySource) async throws -> [String: JSONValue] {
        switch source.format {
        case .yaml:
            try await withConnection { try await $0.request("policy/parse", ["source": .string(source.text)]) }
        case .json:
            try JSONDecoder().decode([String: JSONValue].self, from: Data(source.text.utf8))
        }
    }

    func scan(
        root: String, changed: Bool = false, scheme: String = "", paths: [String] = [],
        scope: String = "project", projectOnly: Bool = false, draft: [String: JSONValue]? = nil,
        progress: AsyncStream<LintScanProgress>.Continuation? = nil,
        onFinding: (@Sendable (LintFinding) -> Void)? = nil
    ) async throws -> LintReport {
        let id = UUID().uuidString
        var params: [String: JSONValue] = [
            "root": .string(root), "scope": .string(scope), "projectOnly": .bool(projectOnly),
            "changed": .bool(changed), "scheme": .string(scheme), "scanId": .string(id)
        ]
        if !paths.isEmpty { params["paths"] = .array(paths.map(JSONValue.string)) }
        if let draft { params["draft"] = .object(draft) }
        if progress != nil { params["progress"] = .bool(true) }
        return try await withConnection { try await $0.scan(id, params, progress: progress, onFinding: onFinding) }
    }

    // Keep networking, digest verification and policy locking in the same
    // runner used by the CLI. Older versions can still edit local rules.
    private func registry<T: Decodable & Sendable>(
        _ operation: String, in context: LintRegistryContext, _ arguments: [String: JSONValue] = [:]
    ) async throws -> T {
        var params = arguments
        params["root"] = .string(context.root)
        params["scope"] = .string(context.scope)
        params["projectOnly"] = .bool(context.projectOnly)
        if let revision = context.revision { params["revision"] = .string(revision) }
        do {
            return try await withConnection { try await $0.request("registry/" + operation, params) }
        } catch let error as LintRunnerError where error.code == -32601 {
            throw LintRunnerError(message: "Update Flowcy Lint in Settings to browse the rule registry.", code: error.code)
        }
    }

    func registrySources(in context: LintRegistryContext) async throws -> [LintRegistrySource] {
        try await registry("sources", in: context)
    }

    func searchRegistry(
        in context: LintRegistryContext, fetcher: String, query: String, page: Int
    ) async throws -> LintRegistryPage {
        try await registry("search", in: context, [
            "fetcher": .string(fetcher), "query": .string(query), "page": .number(Double(page)), "pageSize": 10
        ])
    }

    func installRule(
        _ rule: LintRegistryRule, from fetcher: String, in context: LintRegistryContext
    ) async throws -> LintRegistryRule {
        try await registry("install", in: context, [
            "rule": .string(rule.id), "fetcher": .string(fetcher), "sha256": .string(rule.sha256)
        ])
    }

    func addSource(_ source: LintRegistrySource, in context: LintRegistryContext) async throws -> [LintRegistrySource] {
        var params: [String: JSONValue] = ["name": .string(source.name), "location": .string(source.location)]
        if let url = source.url { params["url"] = .string(url) }
        if let repo = source.repo { params["repo"] = .string(repo) }
        return try await registry("add", in: context, params)
    }

    func removeSource(_ name: String, in context: LintRegistryContext) async throws -> [LintRegistrySource] {
        try await registry("remove", in: context, ["name": .string(name)])
    }

    func previewSplit(root: String, path: String, limit: Int) async throws -> LintSplit {
        try await withConnection {
            try await $0.request("split/preview", [
                "root": .string(root), "path": .string(path), "limit": .number(Double(limit))
            ])
        }
    }

    func applySplit(root: String, path: String, limit: Int, revision: String) async throws {
        let _: JSONValue = try await withConnection {
            try await $0.request("split/apply", [
                "root": .string(root), "path": .string(path), "limit": .number(Double(limit)), "revision": .string(revision)
            ])
        }
    }
}

private actor LintConnection {
    let executable: URL
    private var nextID = 0
    private var child: Process?
    private var stdoutReader: Task<Void, Never>?
    private var input: FileHandle?
    private let writer = DispatchQueue(label: "app.rxlab.flowcy.lint.writer")
    private var pending: [Int: CheckedContinuation<Data, Error>] = [:]
    private var scans: [String: Scan] = [:]

    private struct Scan {
        var findings: [LintFinding] = []
        let progress: AsyncStream<LintScanProgress>.Continuation?
        let onFinding: (@Sendable (LintFinding) -> Void)?
    }
    private struct Header: Decodable {
        struct Failure: Decodable { let message: String; let code: Int? }
        struct Event: Decodable {
            let scanId: String?
            let finding: LintFinding?
            let completed, total, filesScanned: Int?
            let rule: String?

            var progress: LintScanProgress? {
                guard let completed, let total, let filesScanned,
                      completed >= 0, completed <= total, filesScanned >= 0 else { return nil }
                return LintScanProgress(completed: completed, total: total, filesScanned: filesScanned, rule: rule ?? "")
            }
        }
        let id: Int?
        let method: String?
        let error: Failure?
        let params: Event?
    }
    private struct Reply<T: Decodable>: Decodable { let result: T }

    init(executable: URL) {
        self.executable = executable
    }

    deinit {
        try? input?.close()
    }

    func scan(
        _ id: String, _ params: [String: JSONValue],
        progress: AsyncStream<LintScanProgress>.Continuation?, onFinding: (@Sendable (LintFinding) -> Void)?
    ) async throws -> LintReport {
        scans[id] = Scan(progress: progress, onFinding: onFinding)
        defer { scans.removeValue(forKey: id) }
        do {
            let report: LintReport = try await request("scan", params, scanID: id)
            guard report.scanId == id else {
                throw LintRunnerError(message: "The lint runner returned a different scan ID.")
            }
            return report
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard let partial = scans[id]?.findings, !partial.isEmpty else { throw error }
            return LintReport(interrupted: id, findings: partial, failure: error.localizedDescription)
        }
    }

    func request<T: Decodable & Sendable>(
        _ method: String, _ params: [String: JSONValue], scanID: String? = nil
    ) async throws -> T {
        try Task.checkCancellation()
        while let child, !child.isRunning, let stdoutReader { await stdoutReader.value }
        try Task.checkCancellation()
        if child == nil {
            let path = await ShellPathResolver.shared.current()
            try Task.checkCancellation()
            try connect(path: path)
        }
        nextID += 1
        let id = nextID
        let timeout = Task {
            try await Task.sleep(for: .seconds(180))
            cancel(id: id, scanID: scanID, error: LintRunnerError(message: "The lint runner timed out."))
        }
        defer { timeout.cancel() }
        let data: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = continuation
                do {
                    try send(id: id, method: method, params: params)
                } catch {
                    pending.removeValue(forKey: id)?.resume(throwing: error)
                }
            }
        } onCancel: {
            Task { await self.cancel(id: id, scanID: scanID, error: CancellationError()) }
        }
        return try JSONDecoder().decode(Reply<T>.self, from: data).result
    }

    private func cancel(id: Int, scanID: String?, error: Error) {
        guard let continuation = pending.removeValue(forKey: id) else { return }
        continuation.resume(throwing: error)
        guard let scanID else { return }
        nextID += 1
        try? send(id: nextID, method: "cancel", params: ["scanId": .string(scanID)])
    }

    private func send(id: Int, method: String, params: [String: JSONValue]) throws {
        guard let input, let child else { throw LintRunnerError(message: "The lint runner disconnected.") }
        let request: [String: JSONValue] = [
            "jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method), "params": .object(params)
        ]
        let line = try JSONEncoder().encode(request) + Data([10])
        writer.async { [weak self] in
            do {
                try input.write(contentsOf: line)
            } catch {
                Task { await self?.disconnected(child, error: error) }
            }
        }
    }

    private func connect(path: String?) throws {
        guard child == nil else { return }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["serve", "--stdio"]
        var environment = ProcessInfo.processInfo.environment
        if let path, !path.isEmpty { environment["PATH"] = path }
        #if DEBUG
        if environment["FLOWCYLINT_REGISTRY"] == nil {
            environment["FLOWCYLINT_REGISTRY"] = "http://127.0.0.1:3000"
        }
        #endif
        process.environment = environment
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        // A cancelled server can exit between queuing a frame and writing it.
        // Return EPIPE to the writer instead of delivering SIGPIPE to RxCode.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        child = process
        input = stdin.fileHandleForWriting
        let logger = Logger(subsystem: "app.rxlab.flowcy.code", category: "flowcylint")
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            else { logger.debug("\(String(decoding: data, as: UTF8.self), privacy: .private)") }
        }
        let chunks = AsyncStream<Data> { continuation in
            stdout.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    continuation.finish()
                } else {
                    continuation.yield(data)
                }
            }
        }
        // Drain stdout through EOF before resolving pending requests. A process
        // termination callback can run while the last findings are still buffered.
        stdoutReader = Task.detached { [weak self] in
            var buffer = Data()
            for await chunk in chunks {
                let start = buffer.endIndex
                buffer.append(chunk)
                var index = start
                while let newline = buffer[index...].firstIndex(of: 10) {
                    let line = buffer.subdata(in: buffer.startIndex..<newline)
                    buffer.removeSubrange(buffer.startIndex...newline)
                    index = buffer.startIndex
                    if !line.isEmpty { await self?.receive(line, from: process) }
                }
            }
            let error = LintRunnerError(message: "The lint runner exited. Run the scan again to reconnect.")
            await self?.disconnected(process, error: error)
        }
    }

    private func receive(_ data: Data, from process: Process) {
        guard child === process else { return }
        do {
            let header = try JSONDecoder().decode(Header.self, from: data)
            if let id = header.id, let continuation = pending.removeValue(forKey: id) {
                if let error = header.error {
                    continuation.resume(throwing: LintRunnerError(message: error.message, code: error.code))
                }
                else { continuation.resume(returning: data) }
            } else if header.method == "progress", let id = header.params?.scanId, let update = header.params?.progress {
                scans[id]?.progress?.yield(update)
            } else if header.method == "finding", let id = header.params?.scanId, let finding = header.params?.finding {
                scans[id]?.findings.append(finding)
                scans[id]?.onFinding?(finding)
            }
        } catch {
            disconnected(process, error: error)
        }
    }

    private func disconnected(_ process: Process, error: Error) {
        guard child === process else { return }
        child = nil
        stdoutReader = nil
        try? input?.close()
        input = nil
        let interrupted = pending
        pending.removeAll()
        for continuation in interrupted.values { continuation.resume(throwing: error) }
    }
}
