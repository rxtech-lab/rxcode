import Foundation
import Observation
import RxCodeCore

@MainActor @Observable
final class LintWorkspace {
    let root: String
    private let runner: FlowcyLintRunner
    private(set) var scope = "project"
    private(set) var projectOnly = false
    private(set) var policy: LintPolicy?
    private(set) var draft: [String: JSONValue] = [:]
    private(set) var resolved: LintPolicy?
    private(set) var status: String?
    private(set) var validationError: String?
    private(set) var report: LintReport?
    private(set) var resultsArePreview = false
    private(set) var incoming: [LintFinding] = []
    private(set) var scanning = false
    private(set) var progress: LintScanProgress?
    private(set) var installationIssue: String?
    var failure: String?
    var selectedRule = "max-folder-files"
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var validation: Task<Void, Never>?
    @ObservationIgnored private var currentScan: UUID?

    init(root: String, runner: FlowcyLintRunner = .shared) {
        self.root = root
        self.runner = runner
    }

    var dirty: Bool { policy != nil && policy?.document != draft }
    var busy: Bool { status != nil || scanning }
    var setting: LintPolicy.Setting? { resolved?.effective[selectedRule] }

    // Effective settings include the entire catalog, even for an empty project.
    var listedRules: [LintPolicy.Rule] {
        resolved?.catalog.filter { scope == "global" || draft["rules"]?[$0.id] != nil } ?? []
    }

    var availableRules: [LintPolicy.Rule] {
        guard scope == "project" else { return [] }
        return resolved?.catalog.filter { draft["rules"]?[$0.id] == nil } ?? []
    }

    private var registryContext: LintRegistryContext {
        LintRegistryContext(root: root, scope: scope, projectOnly: projectOnly, revision: policy?.revision)
    }

    func sources() async throws -> [LintRegistrySource] {
        try await runner.registrySources(in: registryContext)
    }

    func search(fetcher: String, query: String, page: Int) async throws -> LintRegistryPage {
        try await runner.searchRegistry(in: registryContext, fetcher: fetcher, query: query, page: page)
    }

    func install(_ rule: LintRegistryRule, from fetcher: String) async throws {
        try await changeRegistry {
            let installed = try await runner.installRule(rule, from: fetcher, in: registryContext)
            selectedRule = installed.id
        }
    }

    func addSource(_ source: LintRegistrySource) async throws -> [LintRegistrySource] {
        try await changeRegistry { try await runner.addSource(source, in: registryContext) }
    }

    func removeSource(_ name: String) async throws -> [LintRegistrySource] {
        try await changeRegistry { try await runner.removeSource(name, in: registryContext) }
    }

    // Registry mutations write the same policy as the editor. Never replace a
    // draft, and fetch the new revision and schemas before allowing more edits.
    private func changeRegistry<T>(_ change: () async throws -> T) async throws -> T {
        guard !dirty, !busy else {
            throw LintRunnerError(message: "Finish your edits and save the policy before changing registry settings.")
        }
        status = "Updating lint settings…"
        defer { status = nil }
        let result = try await change()
        report = nil
        do {
            accept(try await runner.policy(root: root, scope: scope, projectOnly: projectOnly))
            installationIssue = nil
        } catch {
            policy = nil
            installationIssue = error.localizedDescription
            throw LintRunnerError(message: "Settings were saved. Reload the policy to see changes. \(error.localizedDescription)")
        }
        return result
    }

    private func reconcileSelection() {
        let rules = listedRules
        if !rules.contains(where: { $0.id == selectedRule }) {
            selectedRule = rules.first?.id ?? ""
        }
    }

    func addRule(_ id: String) {
        guard !busy, availableRules.contains(where: { $0.id == id }) else { return }
        selectedRule = id
        set("enabled", to: true)
    }

    func removeRule(_ id: String) {
        guard !busy, var rules = draft["rules"]?.objectValue,
              rules.removeValue(forKey: id) != nil else { return }
        update("rules", to: .object(rules))
    }

    // A project can mask a global value. Keep controls on the selected layer
    // while the captions show the effective project values and their sources.
    var afterTurnSelection: Bool {
        draft["afterTurn"]?.boolValue ?? (scope == "global" ? false : resolved?.afterTurn ?? false)
    }

    func optionSelection(_ key: String, defaultValue: JSONValue) -> JSONValue {
        if let selected = override(key, option: true) { return selected }
        return scope == "global" ? defaultValue : setting?.options[key] ?? defaultValue
    }

    var splitLimit: Int {
        guard let limit = resolved?.effective["max-folder-files"]?.options["maxFiles"]?.numberValue,
              let count = Int(exactly: limit) else { return 0 }
        return count
    }

    private func accept(_ result: LintPolicy) {
        validation?.cancel()
        policy = result
        draft = result.document
        resolved = result
        validationError = nil
        reconcileSelection()
    }

    func run() {
        guard !busy, !dirty else { return }
        // A failed policy reload must not leave the last scan looking current.
        report = nil
        load(scope: "project", projectOnly: false, scanAfterLoad: true)
    }

    func load(scope: String, projectOnly: Bool, scanAfterLoad: Bool = false) {
        guard !busy else { return }
        status = "Loading lint settings…"
        work = Task { [self] in
            defer { status = nil }
            do {
                await LintInstallationModel.shared.refresh()
                let result = try await runner.policy(root: root, scope: scope, projectOnly: projectOnly)
                try Task.checkCancellation()
                self.scope = scope
                self.projectOnly = projectOnly
                installationIssue = nil
                report = nil
                accept(result)
                if scanAfterLoad { try await scan(draft: nil) }
            } catch is CancellationError {
            } catch {
                if policy == nil { installationIssue = error.localizedDescription }
                else { failure = error.localizedDescription }
            }
        }
    }

    func override(_ key: String, option: Bool = false) -> JSONValue? {
        let settings = draft["rules"]?[selectedRule]
        return option ? settings?["options"]?[key] : settings?[key]
    }

    func set(_ key: String, to value: JSONValue?, option: Bool = false) {
        guard !selectedRule.isEmpty else { return }
        var rules = draft["rules"]?.objectValue ?? [:]
        var settings = rules[selectedRule]?.objectValue ?? [:]
        if option {
            var options = settings["options"]?.objectValue ?? [:]
            options[key] = value
            settings["options"] = options.isEmpty ? nil : .object(options)
        } else {
            settings[key] = value
        }
        rules[selectedRule] = settings.isEmpty ? nil : .object(settings)
        update("rules", to: .object(rules))
    }

    func update(_ key: String, to value: JSONValue?) {
        draft[key] = value
        if key == "rules", policy != nil { reconcileSelection() }
        report = nil
        validation?.cancel()
        validation = Task {
            do {
                try await Task.sleep(for: .milliseconds(120))
                let result = try await validate(draft)
                try Task.checkCancellation()
                resolved = result
                reconcileSelection()
                validationError = nil
            } catch {
                if !Task.isCancelled { validationError = error.localizedDescription }
            }
        }
    }

    private func validate(_ document: [String: JSONValue]) async throws -> LintPolicy {
        try await runner.policy(root: root, scope: scope, projectOnly: projectOnly, draft: document)
    }

    func source() async throws -> LintPolicySource {
        try await runner.source(for: draft)
    }

    func useSource(_ source: LintPolicySource) async throws {
        let document = try await runner.parse(source)
        let result = try await validate(document)
        try Task.checkCancellation()
        validation?.cancel()
        validationError = nil
        resolved = result
        draft = document
        reconcileSelection()
        report = nil
    }

    /// The revision is deliberately taken from the initial read, never a preview.
    /// Conflicts must leave the exact draft available in the source editor.
    func save() {
        guard let policy, dirty, !busy else { return }
        validation?.cancel()
        status = "Saving lint settings…"
        work = Task {
            defer { status = nil }
            do {
                let saved = try await runner.policy(root: root, scope: scope, projectOnly: projectOnly,
                                                    draft: draft, saving: policy.revision)
                accept(saved)
                report = nil
            } catch {
                failure = error.localizedDescription
            }
        }
    }

    func preview() {
        guard policy != nil, !busy else { return }
        validation?.cancel()
        report = nil
        status = "Validating settings…"
        work = Task {
            defer { status = nil }
            do {
                resolved = try await validate(draft)
                try Task.checkCancellation()
                validationError = nil
                try await scan(draft: draft)
            } catch is CancellationError {
            } catch {
                failure = error.localizedDescription
            }
        }
    }

    private func scan(draft: [String: JSONValue]?) async throws {
        let id = UUID()
        currentScan = id
        resultsArePreview = draft != nil
        report = nil
        status = nil
        scanning = true
        // Each event is a complete snapshot. Keep the latest if the UI is busy.
        let updates = AsyncStream<LintScanProgress>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let listener = Task {
            for await update in updates.stream {
                guard currentScan == id else { return }
                progress = update
            }
        }
        defer {
            updates.continuation.finish()
            listener.cancel()
            progress = nil
            currentScan = nil
            scanning = false
            incoming = []
        }
        let result = try await runner.scan(
            root: root, scope: scope, projectOnly: projectOnly, draft: draft,
            progress: updates.continuation
        ) { [weak self] finding in
            Task { @MainActor [weak self] in
                guard let self, self.currentScan == id else { return }
                self.incoming.append(finding)
            }
        }
        try Task.checkCancellation()
        report = result
    }

    func stop() {
        validation?.cancel()
        if scanning { work?.cancel() }
    }

    func previewSplit(path: String) async throws -> LintSplit {
        try await runner.previewSplit(root: root, path: path, limit: splitLimit)
    }

    func applySplit(path: String, revision: String) async throws {
        try await runner.applySplit(root: root, path: path, limit: splitLimit, revision: revision)
        if resultsArePreview { preview() } else { run() }
    }
}
