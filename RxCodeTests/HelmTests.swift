import XCTest
@testable import RxCode

@MainActor
final class HelmTests: XCTestCase {
    func testCatalogAndReleasesUseScopedStructuredCommands() async throws {
        let runner = Runner([
            #"[{"name":"tools","url":"https://user:pass@charts.example.org/path?token=hidden"}]"#,
            #"[{"name":"tools/metrics","version":"1.4.1","description":"Chart"}]"#,
            #"[{"name":"metrics","namespace":"ops","chart":"metrics-1.4.1","status":"deployed"}]"#,
            "[]"
        ])
        let helm = Helm(run: { await runner.run($0) })
        let repos = try await helm.repositories()
        XCTAssertEqual(repos.first?.displayURL, "https://charts.example.org/path")
        let charts = try await helm.charts()
        XCTAssertEqual(charts.first?.version, "1.4.1")
        let releases = try await helm.releases(context: "team dev", namespace: "ops")
        XCTAssertEqual(releases.first?.id, "ops/metrics")
        _ = try await helm.releases(context: "team dev", namespace: nil)
        let calls = await runner.calls
        XCTAssertEqual(calls, [
            ["repo", "list", "-o", "json"],
            ["search", "repo", "-o", "json"],
            ["list", "--kube-context=team dev", "--namespace=ops", "--max=256", "--offset=0", "-o", "json"],
            ["list", "--kube-context=team dev", "--all-namespaces", "--max=256", "--offset=0", "-o", "json"]
        ])
    }

    func testAddAndInstallPinVersionContextNamespaceAndValues() async throws {
        let runner = Runner(["", repositories, repositories, charts])
        let helm = Helm(run: { await runner.run($0) }, currentContext: { "team dev" })
        try await helm.addRepository(name: "tools", url: "https://charts.example.org")
        let repository = try await helm.repository(for: chart)
        try await helm.install(chart: chart, release: "my-metrics", context: "team dev", namespace: "ops",
                               createNamespace: true, values: URL(filePath: "/example/team values.yaml"), repository: repository)
        let calls = await runner.calls
        XCTAssertEqual(calls, [
            ["repo", "add", "tools", "https://charts.example.org"],
            ["repo", "list", "-o", "json"],
            ["repo", "list", "-o", "json"],
            ["search", "repo", "-o", "json"],
            ["install", "my-metrics", "tools/metrics", "--version=1.4.1", "--kube-context=team dev",
             "--namespace=ops", "--create-namespace", "--values=/example/team values.yaml"]
        ])
    }

    func testChangedRepositoryOrChartStopsBeforeInstallation() async throws {
        for outputs in [
            [repositories, "[]"],
            [repositories, #"[{"name":"tools","url":"https://charts.example.org?source=changed"}]"#],
            [repositories, repositories, #"[{"name":"tools/metrics","version":"1.4.2"}]"#]
        ] {
            let runner = Runner(outputs)
            let helm = Helm(run: { await runner.run($0) }, currentContext: { "dev" })
            let repository = try await helm.repository(for: chart)
            await assertRejected {
                try await helm.install(chart: chart, release: "metrics", context: "dev", namespace: "ops", repository: repository)
            }
            let calls = await runner.calls
            XCTAssertFalse(calls.contains { $0.first == "install" })
        }
    }

    func testPluginListingSupportsHelm3And4AndInstallKeepsSignatureDefaults() async throws {
        let runner = Runner([
            "NAME \tVERSION\tTYPE  \tAPIVERSION\tPROVENANCE\tSOURCE\nhello\t1.0.0  \tcli/v1\tlegacy    \tunsigned  \tunknown\n",
            "NAME\tVERSION\tDESCRIPTION\nlegacy\t2.0.0\tA tool\n"
        ])
        let helm = Helm(run: { await runner.run($0) })
        let modern = try await helm.plugins()
        XCTAssertEqual(modern.first?.name, "hello")
        XCTAssertEqual(modern.first?.type, "cli/v1")
        XCTAssertEqual(modern.first?.provenance, "unsigned")
        let legacy = try await helm.plugins()
        XCTAssertEqual(legacy.first?.version, "2.0.0")
        XCTAssertNil(legacy.first?.provenance)
        let source = "https://example.org/hello"
        try await helm.installPlugin(source: source, version: "v1.0.0")
        for bad in ["--verify=false", "file:///plugin", "http://example.org/hello", "https://user:pass@example.org/hello"] {
            await assertRejected { try await helm.installPlugin(source: bad, version: "") }
        }
        await assertRejected { try await helm.installPlugin(source: source, version: "--insecure-skip-tls-verify") }
        let calls = await runner.calls
        XCTAssertEqual(calls, [
            ["plugin", "list"], ["plugin", "list"], ["plugin", "install", source, "--version=v1.0.0"]
        ])
    }

    func testVersionlessPluginKeepsSourceOutOfDisplayedFields() async throws {
        let runner = Runner([
            "NAME \tVERSION\tTYPE  \tAPIVERSION\tPROVENANCE\tSOURCE\nhello\t       \tcli/v1\tlegacy    \tunsigned  \thttps://private.invalid/plugin\n",
            "NAME VERSION DESCRIPTION\nlegacy 1.2.3 A legacy tool\n"
        ])
        let helm = Helm(run: { await runner.run($0) })
        let modern = try await helm.plugins()
        XCTAssertEqual(modern.first?.version, "")
        XCTAssertEqual(modern.first?.type, "cli/v1")
        XCTAssertEqual(modern.first?.provenance, "unsigned")
        let legacy = try await helm.plugins()
        XCTAssertEqual(legacy.first?.version, "1.2.3")
        XCTAssertNil(legacy.first?.type)
        XCTAssertNil(legacy.first?.provenance)
    }

    func testInvalidOrChangedTargetsNeverReachHelm() async {
        let runner = Runner([])
        let helm = Helm(run: { await runner.run($0) }, currentContext: { "dev" })
        for url in ["file:///repo", "https://token@example.org/repo", "https://example.org?token=foo", "http://example.org"] {
            await assertRejected { try await helm.addRepository(name: "tools", url: url) }
        }
        await assertRejected { try await helm.addRepository(name: "--force-update", url: "https://example.org") }
        await assertRejected { try await helm.install(chart: chart, release: "metrics", context: "prod", namespace: "ops") }
        await assertRejected { try await helm.install(chart: chart, release: "--debug", context: "dev", namespace: "ops") }
        await assertRejected { try await helm.install(chart: chart, release: "metrics", context: "dev", namespace: "") }
        for name in ["../local", "tools/..", "--post-renderer", "https://example.org/evil"] {
            let other = Helm.Chart(name: name, version: "1.4.1", description: nil)
            await assertRejected { try await helm.install(chart: other, release: "metrics", context: "dev", namespace: "ops") }
        }
        let calls = await runner.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testKubeconfigPreviewPreservesSpacesAndRejectsConflictsAndDanglingUsers() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()) team config")
        try Data().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let entry = "cdev team\0local\0dev-user\0slocal\0udev-user\0"
        let runner = Runner([entry, ""])
        let preview = try await KubeConfigFiles.preview(url, run: { await runner.run($0) })
        XCTAssertEqual(preview.contexts, ["dev team"])
        let calls = await runner.calls
        XCTAssertEqual(calls.first?.prefix(4), ["config", "view", "--kubeconfig=\(url.path)", "-o"])
        XCTAssertFalse(calls.joined().contains("--raw"))
        for outputs in [[entry, "cdev team\0other\0\0"], [entry, "slocal\0"], [entry, "udev-user\0"],
                        [entry, "cother\0local\0\0"], [entry, "cother\0remote\0dev-user\0"],
                        ["cdev team\0local\0missing\0slocal\0"], ["cdev team\0unknown\0\0"], [""]] {
            let invalid = Runner(outputs)
            await assertRejected { _ = try await KubeConfigFiles.preview(url, run: { await invalid.run($0) }) }
        }
        try Data("changed".utf8).write(to: url, options: .atomic)
        let sameNames = Runner([entry, ""])
        let changed = try await KubeConfigFiles.preview(url, run: { await sameNames.run($0) })
        XCTAssertNotEqual(changed, preview)
    }

    func testKubeconfigOverlayPreservesOriginalSearchPathAndSeparatesSelection() {
        let original = ["KUBECONFIG": "/example/a:/example/b"]
        var environment = original
        KubeConfigFiles.apply(to: &environment, linked: [])
        XCTAssertEqual(environment, original)
        KubeConfigFiles.apply(to: &environment, linked: ["/example/team config"])
        let files = environment["KUBECONFIG"]?.components(separatedBy: ":") ?? []
        XCTAssertTrue(files.first?.hasSuffix("/RxCode/Kubernetes/current-context") == true)
        XCTAssertEqual(Array(files.dropFirst()), ["/example/a", "/example/b", "/example/team config"])
    }

    private let chart = Helm.Chart(name: "tools/metrics", version: "1.4.1", description: nil)
    private let repositories = #"[{"name":"tools","url":"https://charts.example.org"}]"#
    private let charts = #"[{"name":"tools/metrics","version":"1.4.1"}]"#

    private func assertRejected(file: StaticString = #filePath, line: UInt = #line, _ operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Expected operation to be rejected.", file: file, line: line)
        } catch {}
    }

    private actor Runner {
        private var outputs: [String]
        private(set) var calls: [[String]] = []

        init(_ outputs: [String]) { self.outputs = outputs }

        func run(_ arguments: [String]) -> String {
            calls.append(arguments)
            return outputs.isEmpty ? "" : outputs.removeFirst()
        }
    }
}
