import Foundation

nonisolated struct Helm: Sendable {
    struct Chart: Decodable, Identifiable, Sendable, Hashable {
        let name: String
        let version: String
        let description: String?
        var appVersion: String? = nil
        var id: String { name }

        private enum CodingKeys: String, CodingKey {
            case name, version, description
            case appVersion = "app_version"
        }

        /// The repository alias, the part before the slash.
        var repositoryName: String { String(name.prefix { $0 != "/" }) }
        /// The chart name without its repository alias.
        var shortName: String { String(name.split(separator: "/").last ?? Substring(name)) }

        func with(version: String, appVersion: String?) -> Chart {
            Chart(name: name, version: version, description: description, appVersion: appVersion)
        }

        var isInstallable: Bool {
            name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_.-]*\/[A-Za-z0-9][A-Za-z0-9_.-]*/) != nil &&
            version.wholeMatch(of: /v?[0-9][0-9A-Za-z.+-]*/) != nil
        }
    }

    struct Release: Decodable, Identifiable, Sendable {
        let name: String
        let namespace: String
        let chart: String
        let status: String
        var id: String { "\(namespace)/\(name)" }
    }

    struct Plugin: Identifiable, Sendable {
        let name: String
        let version: String
        let type: String?
        let provenance: String?
        var id: String { name }
    }

    struct Repository: Decodable, Identifiable, Sendable, Equatable {
        let name: String
        private let url: String
        var id: String { name }
        var displayURL: String {
            guard var parts = URLComponents(string: url), parts.host != nil else { return "—" }
            parts.user = nil
            parts.password = nil
            parts.query = nil
            parts.fragment = nil
            return parts.string ?? "—"
        }
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private let run: Kubectl.Run
    private let currentContext: @Sendable () async throws -> String?

    init(run: @escaping Kubectl.Run = { try await Helm.execute($0) },
         currentContext: @escaping @Sendable () async throws -> String? = { try await Kubectl().config().current }) {
        self.run = run
        self.currentContext = currentContext
    }

    func repositories() async throws -> [Repository] {
        try await read(["repo", "list"])
    }

    func repository(for chart: Chart) async throws -> Repository {
        let name = chart.name.prefix { $0 != "/" }
        guard chart.isInstallable, let repository = try await repositories().first(where: { $0.name == name }) else {
            throw Failure("The chart repository is unavailable. Refresh the chart list and try again.")
        }
        return repository
    }

    func charts() async throws -> [Chart] {
        try await read(["search", "repo"])
    }

    /// Every version of `chart` in its repository index, newest first.
    func versions(of chart: Chart) async throws -> [Chart] {
        guard chart.isInstallable else { throw Failure("The chart name is invalid.") }
        let all: [Chart] = try await read(["search", "repo", chart.name, "--versions"])
        return all.filter { $0.name == chart.name && $0.isInstallable }
    }

    enum ShowPart: String, Sendable { case chart, readme, values }

    /// `helm show` output for one chart version: its Chart.yaml, README or default values.
    func show(_ part: ShowPart, chart: Chart) async throws -> String {
        guard chart.isInstallable else { throw Failure("The chart name or version is invalid.") }
        return try await run(["show", part.rawValue, chart.name, "--version=\(chart.version)"])
    }

    func metadata(of chart: Chart) async throws -> ChartMetadata {
        ChartMetadata(yaml: try await show(.chart, chart: chart))
    }

    func plugins() async throws -> [Plugin] {
        // Helm 3 and 4 only support tabular plugin output. Ignore source URLs
        // and free-form descriptions, which may contain sensitive information.
        let output = try await run(["plugin", "list"])
        // Keep blank cells. Helm permits versionless plugins, and shifting the
        // remaining columns would expose SOURCE in the PROVENANCE column.
        let rows = output.split(whereSeparator: \.isNewline).map { line in
            if !line.contains("\t") {
                return line.split(whereSeparator: \.isWhitespace).map(String.init)
            }
            return line.split(separator: "\t", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
        }
        guard let columns = rows.first, columns.starts(with: ["NAME", "VERSION"]) else {
            throw Failure("Could not read the list of Helm plugins.")
        }
        return rows.dropFirst().compactMap { row in
            guard row.count >= 2, !row[0].isEmpty else { return nil }
            func value(_ column: String) -> String? {
                guard row.count >= columns.count, let index = columns.firstIndex(of: column), !row[index].isEmpty else { return nil }
                return row[index]
            }
            return Plugin(name: row[0], version: row[1],
                          type: value("TYPE"), provenance: value("PROVENANCE"))
        }
    }

    static func validPlugin(source: String, version: String) -> Bool {
        guard let url = httpsURL(source), url.path.count > 1 else { return false }
        return version.isEmpty || version.wholeMatch(of: /v?[0-9][0-9A-Za-z.+-]*/) != nil
    }

    func installPlugin(source: String, version: String) async throws {
        guard Self.validPlugin(source: source, version: version) else {
            throw Failure("Enter an HTTPS plugin URL and a valid version.")
        }
        var arguments = ["plugin", "install", source]
        if !version.isEmpty { arguments.append("--version=\(version)") }
        _ = try await run(arguments)
    }

    func releases(context: String, namespace: String?) async throws -> [Release] {
        guard Self.validContext(context), namespace.map(Self.validNamespace) ?? true else {
            throw Failure("Choose a Kubernetes context and a valid namespace.")
        }
        let scope = namespace.map { "--namespace=\($0)" } ?? "--all-namespaces"
        var result: [Release] = []
        while true {
            let batch: [Release] = try await read([
                "list", "--kube-context=\(context)", scope, "--max=256", "--offset=\(result.count)"
            ])
            result += batch
            if batch.count < 256 { return result }
            try Task.checkCancellation()
        }
    }

    @concurrent
    private func read<T: Decodable & Sendable>(_ arguments: [String]) async throws -> [T] {
        let output = try await run(arguments + ["-o", "json"])
        guard !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        do {
            return try JSONDecoder().decode([T].self, from: Data(output.utf8))
        } catch {
            throw Failure("Could not read the Helm response. Check your Helm installation.")
        }
    }

    private static func httpsURL(_ source: String) -> URLComponents? {
        guard let parts = URLComponents(string: source, encodingInvalidCharacters: false),
              parts.scheme?.lowercased() == "https", parts.host?.isEmpty == false,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else { return nil }
        return parts
    }

    static func validRepository(name: String, url: String) -> Bool {
        name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_.-]*/) != nil && httpsURL(url) != nil
    }

    func addRepository(name: String, url: String) async throws {
        guard Self.validRepository(name: name, url: url) else {
            throw Failure("Use a repository name and an HTTPS address without credentials or query parameters.")
        }
        _ = try await run(["repo", "add", name, url])
    }

    func updateRepositories() async throws {
        _ = try await run(["repo", "update"])
    }

    static func validRelease(_ name: String) -> Bool {
        name.count <= 53 && name.wholeMatch(of: /[a-z0-9](?:[-a-z0-9]*[a-z0-9])?(?:\.[a-z0-9](?:[-a-z0-9]*[a-z0-9])?)*/) != nil
    }

    static func validNamespace(_ name: String) -> Bool {
        name.count <= 63 && name.wholeMatch(of: /[a-z0-9](?:[-a-z0-9]*[a-z0-9])?/) != nil
    }

    private static func validContext(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("\0")
    }

    func install(chart: Chart, release: String, context: String, namespace: String,
                 createNamespace: Bool = false, values: [URL] = [], repository: Repository? = nil) async throws {
        guard chart.isInstallable, Self.validRelease(release), Self.validNamespace(namespace),
              Self.validContext(context) else {
            throw Failure("Check the chart, release name, context and namespace.")
        }
        var arguments = [
            "install", release, chart.name, "--version=\(chart.version)",
            "--kube-context=\(context)", "--namespace=\(namespace)"
        ]
        if createNamespace { arguments.append("--create-namespace") }
        // Later files take precedence, so callers pass overrides last.
        for file in values {
            guard file.isFileURL, file.path.hasPrefix("/"), !file.path.contains("\0") else {
                throw Failure("Choose a local values file.")
            }
            arguments.append("--values=\(file.path)")
        }
        // A repository alias can be repointed while the user reviews the installation.
        if let repository {
            guard try await self.repository(for: chart) == repository else {
                throw Failure("The chart or repository changed. Refresh the chart list and review it again.")
            }
            func listed(_ items: [Chart]) -> Bool { items.contains { $0.name == chart.name && $0.version == chart.version } }
            // The latest version is in the search results; older ones need the full version list.
            var found = listed(try await charts())
            if !found { found = listed(try await versions(of: chart)) }
            guard found else {
                throw Failure("The chart or repository changed. Refresh the chart list and review it again.")
            }
        }
        guard try await currentContext() == context else {
            throw Failure("The active context changed. Refresh and try again.")
        }
        try Task.checkCancellation()
        _ = try await run(arguments)
    }

    @concurrent
    private static func execute(_ arguments: [String]) async throws -> String {
        var environment = ProcessInfo.processInfo.environment
        KubeConfigFiles.apply(to: &environment)
        // Helm environment overrides must not redirect the selected cluster.
        for key in environment.keys where key.hasPrefix("HELM_KUBE") { environment[key] = nil }
        let shellPath = await ShellPathResolver.shared.current()
        let path = [shellPath, environment["PATH"], "/opt/homebrew/bin", "/usr/local/bin"]
            .compactMap { $0 }.joined(separator: ":")
        environment["PATH"] = path
        let candidates = path.split(separator: ":").filter { $0.hasPrefix("/") }.map { "\($0)/helm" }
        guard let executable = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw Failure("Install the Helm CLI to manage charts and releases in RxCode.")
        }
        try Task.checkCancellation()
        let installing = arguments.first == "install"
        let showing = arguments.first == "show"
        let installingPlugin = arguments.starts(with: ["plugin", "install"])
        // A local directory matching repo/chart takes precedence over the chart repository.
        let cwd = FileManager.default.homeDirectoryForCurrentUser
        if installing || showing, FileManager.default.fileExists(atPath: cwd.appendingPathComponent(arguments[2]).path) {
            throw Failure("A local path shadows this Helm chart. Rename the file or directory before installing.")
        }
        let result = try await WebDesignProcess.run(
            executable: executable, arguments: arguments, cwd: cwd, environment: environment,
            timeout: .seconds(installing || installingPlugin ? 330 : showing ? 120 : 60)
        )
        guard result.exitCode != 0 else { return result.stdout }
        // Diagnostics and release notes can contain credentials and chart values.
        let text = result.stderr.lowercased()
        if text.contains("no repositories") && (arguments.starts(with: ["repo", "list"]) || arguments.first == "search") {
            return "[]"
        }
        if text.contains("already exists") || text.contains("cannot re-use a name") {
            throw Failure("This name is already in use. Choose a different name.")
        }
        if text.contains("forbidden") || text.contains("unauthorized") {
            throw Failure("Access denied. Check your credentials and permissions.")
        }
        if arguments.first == "repo" {
            throw Failure("Helm could not access the repository. Check its address and your connection.")
        }
        if installingPlugin {
            throw Failure("Helm could not install the plugin. Check the source, version and signature requirements of your Helm installation.")
        }
        if showing {
            throw Failure("Helm could not download the chart details. Check your connection and the repository.")
        }
        if installing {
            if text.contains("yaml:") || text.contains("unmarshal") {
                throw Failure("Helm could not read the chart values. Check the YAML syntax and value types before retrying.")
            }
            throw Failure("Helm could not install the chart. Check the namespace, chart values and release status before retrying.")
        }
        throw Failure("Helm failed (exit \(result.exitCode)). Check your configuration and connection.")
    }
}
