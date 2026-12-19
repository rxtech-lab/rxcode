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
                               createNamespace: true, values: [URL(filePath: "/example/team values.yaml")], repository: repository)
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

    func testOlderVersionInstallChecksFullVersionListAndShowPinsVersion() async throws {
        let older = chart.with(version: "1.3.0", appVersion: nil)
        let runner = Runner([
            "README", repositories, charts,
            #"[{"name":"tools/metrics","version":"1.4.1"},{"name":"tools/metrics","version":"1.3.0","app_version":"2.0"},{"name":"tools/metrics-extra","version":"9.9.9"}]"#,
            ""
        ])
        let helm = Helm(run: { await runner.run($0) }, currentContext: { "dev" })
        _ = try await helm.show(.readme, chart: older)
        try await helm.install(chart: older, release: "metrics", context: "dev", namespace: "ops",
                               values: [URL(filePath: "/tmp/a.yaml"), URL(filePath: "/tmp/b.json")],
                               repository: try JSONDecoder().decode([Helm.Repository].self, from: Data(repositories.utf8))[0])
        let calls = await runner.calls
        XCTAssertEqual(calls[0], ["show", "readme", "tools/metrics", "--version=1.3.0"])
        XCTAssertEqual(calls[3], ["search", "repo", "tools/metrics", "--versions", "-o", "json"])
        XCTAssertEqual(calls.last, ["install", "metrics", "tools/metrics", "--version=1.3.0", "--kube-context=dev",
                                    "--namespace=ops", "--values=/tmp/a.yaml", "--values=/tmp/b.json"])
    }

    func testVersionsFilterOtherChartsAndKeepAppVersion() async throws {
        let runner = Runner([#"[{"name":"tools/metrics","version":"1.4.1","app_version":"3.1"},{"name":"tools/metrics-x","version":"1"}]"#])
        let versions = try await Helm(run: { await runner.run($0) }).versions(of: chart)
        XCTAssertEqual(versions.map(\.version), ["1.4.1"])
        XCTAssertEqual(versions.first?.appVersion, "3.1")
    }

    func testChartMetadataParsesHelmShowChart() {
        let yaml = """
        annotations:
          category: WorkFlow
        apiVersion: v2
        appVersion: 3.1.0
        description: Apache Airflow is a tool to express and execute workflows
          as directed acyclic graphs.
        home: https://bitnami.com
        icon: https://example.org/airflow.png
        keywords:
        - apache
        - airflow
        maintainers:
        - name: Broadcom, Inc. All Rights Reserved.
          url: https://github.com/bitnami/charts
        - email: ops@example.org
          name: Ops
        name: airflow
        sources:
        - https://github.com/bitnami/charts/tree/main/bitnami/airflow
        version: 25.0.2
        """
        let metadata = ChartMetadata(yaml: yaml)
        XCTAssertEqual(metadata.description, "Apache Airflow is a tool to express and execute workflows as directed acyclic graphs.")
        XCTAssertEqual(metadata.appVersion, "3.1.0")
        XCTAssertEqual(metadata.home, "https://bitnami.com")
        XCTAssertEqual(metadata.keywords, ["apache", "airflow"])
        XCTAssertEqual(metadata.maintainers.map(\.name), ["Broadcom, Inc. All Rights Reserved.", "Ops"])
        XCTAssertEqual(metadata.maintainers.last?.email, "ops@example.org")
        XCTAssertEqual(metadata.sources.count, 1)
    }

    func testValuesYAMLReadsAndWritesScalarsKeepingComments() {
        let yaml = """
        # Global
        global:
          imageRegistry: "" # registry override
          imagePullSecrets: []
        auth:
          username: user
          password: ''
          existingSecret:
        replicaCount: 1
        extraEnv:
          - name: A
            value: b
        config: |
          key: value
        service:
          type: ClusterIP
          ports:
            http: 8080
        """
        let leaves = HelmValuesYAML.leaves(in: yaml)
        XCTAssertEqual(HelmValuesYAML.parse(leaves[["auth", "username"]]!.raw), .string("user"))
        XCTAssertEqual(HelmValuesYAML.parse(leaves[["service", "ports", "http"]]!.raw), .number(8080))
        XCTAssertNil(leaves[["global"]])
        XCTAssertNil(leaves[["extraEnv", "name"]])
        XCTAssertNil(leaves[["config", "key"]])
        XCTAssertFalse(leaves[["config"]]!.writable)

        let result = HelmValuesYAML.apply([
            ["global", "imageRegistry"]: .string("registry.example.org"),
            ["auth", "password"]: .string("it's \"secret\""),
            ["auth", "existingSecret"]: .string("creds"),
            ["auth", "username"]: .string("user"),
            ["replicaCount"]: .number(3),
            ["service", "ports", "http"]: .string("8080"),
            ["ingress", "hostname"]: .string("airflow.example.org")
        ], to: yaml)
        XCTAssertTrue(result.yaml.contains(#"  imageRegistry: "registry.example.org" # registry override"#))
        XCTAssertTrue(result.yaml.contains(#"  password: "it's \"secret\"""#))
        XCTAssertTrue(result.yaml.contains(#"  existingSecret: "creds""#))
        XCTAssertTrue(result.yaml.contains("  username: user\n"))
        XCTAssertTrue(result.yaml.contains("replicaCount: 3\n"))
        XCTAssertTrue(result.yaml.contains("    http: 8080"))
        XCTAssertEqual(result.missing, [["ingress", "hostname"]: .string("airflow.example.org")])
        XCTAssertEqual(HelmValuesYAML.values(at: [["auth", "password"]], in: result.yaml)[["auth", "password"]],
                       .string("it's \"secret\""))
        XCTAssertEqual(HelmValuesYAML.nest(result.missing), ["ingress": ["hostname": "airflow.example.org"]])
    }

    func testValuesFormParsesAgentReplyAndCoercesValues() throws {
        let reply = """
        Here is the form:
        ```json
        {"summary":"Set credentials.","schema":{"type":"object","required":["auth"],"properties":{
          "auth":{"type":"object","properties":{"password":{"type":"string","format":"password"},"port":{"type":"integer","default":5432}}},
          "replicaCount":{"type":"integer","default":1}}}}
        ```
        """
        let form = try XCTUnwrap(HelmValuesForm.parse(reply: reply, chartVersion: "1.0.0", generatedBy: "Test"))
        XCTAssertEqual(form.fields.map(\.dottedPath), ["auth.password", "auth.port", "replicaCount"])
        XCTAssertTrue(form.fields[0].isSecret)
        XCTAssertFalse(form.schema.contains("required"))
        XCTAssertEqual(HelmValuesForm.coerce(.string("3"), to: "integer"), .number(3))
        XCTAssertEqual(HelmValuesForm.coerce(.number(8080), to: "string"), .string("8080"))
        XCTAssertNil(HelmValuesForm.coerce(.string("x"), to: "boolean"))
        XCTAssertNil(HelmValuesForm.parse(reply: "no json", chartVersion: "1", generatedBy: "Test"))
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
