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
        if result.effective[selectedRule] == nil, let first = result.catalog.first { selectedRule = first.id }
    }

    func load(scope: String, projectOnly: Bool, install: Bool = false) {
        guard !busy else { return }
        status = install ? "Installing flowcylint…" : "Loading lint settings…"
        work = Task { [self] in
            defer { status = nil }
            do {
                if install {
                    _ = try await FlowcyLintInstallation.shared.install { [weak self] message in
                        Task { @MainActor [weak self] in
                            if self?.status != nil { self?.status = message }
                        }
                    }
                }
                let result = try await runner.policy(root: root, scope: scope, projectOnly: projectOnly)
                try Task.checkCancellation()
                self.scope = scope
                self.projectOnly = projectOnly
                installationIssue = nil
                report = nil
                accept(result)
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
        report = nil
        validation?.cancel()
        validation = Task {
            do {
                try await Task.sleep(for: .milliseconds(120))
                let result = try await validate(draft)
                try Task.checkCancellation()
                resolved = result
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
        report = nil
    }

    /// The revision is deliberately taken from the initial read, never a preview.
    /// Conflicts must leave the exact draft available in the source editor.
    func run(save: Bool) {
        guard let policy, !busy else { return }
        validation?.cancel()
        let id = UUID()
        currentScan = id
        resultsArePreview = !save
        incoming = []
        report = nil
        status = save && dirty ? "Saving lint settings…" : "Validating settings…"
        work = Task { [self] in
            defer {
                currentScan = nil
                status = nil
                scanning = false
                incoming = []
            }
            do {
                if save {
                    let saved = try await runner.policy(root: root, scope: scope, projectOnly: projectOnly,
                                                        draft: dirty ? draft : nil, saving: dirty ? policy.revision : nil)
                    accept(saved)
                } else {
                    resolved = try await validate(draft)
                }
                try Task.checkCancellation()
                validationError = nil
                status = nil
                scanning = true
                let result = try await runner.scan(
                    root: root, scope: scope, projectOnly: projectOnly, draft: save ? nil : draft
                ) { [weak self] finding in
                    Task { @MainActor [weak self] in
                        guard let self, self.currentScan == id else { return }
                        self.incoming.append(finding)
                    }
                }
                try Task.checkCancellation()
                report = result
            } catch is CancellationError {
            } catch {
                failure = error.localizedDescription
            }
        }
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
        run(save: false)
    }
}
