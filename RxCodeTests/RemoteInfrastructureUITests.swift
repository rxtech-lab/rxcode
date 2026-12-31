import Foundation
import RuntimeProtocol
import XCTest
@testable import RxCode

@MainActor
final class RemoteInfrastructureUITests: XCTestCase {
    func testRemoteKubectlDecodesConfigResourcesMetricsAndHelm() async throws {
        let client = RemoteKubectl(machineID: "remote-1") { command in
            switch command {
            case .config:
                return RuntimeKubernetesReply(contexts: ["prod", "staging"], currentContext: "prod")
            case .list(let kind, _, _, let metadataOnly, _):
                if kind == "secrets" {
                    XCTAssertTrue(metadataOnly)
                    return RuntimeKubernetesReply(output: "db-secret\0default\0sec-1\02026-12-30T10:00:00Z\0\0Secret\0")
                }
                return RuntimeKubernetesReply(output: """
                {"items":[{"metadata":{"name":"web-0","namespace":"app","uid":"pod-uid-1"},"spec":{"containers":[{"name":"web","image":"nginx:1.27"}]},"status":{"phase":"Running","containerStatuses":[{"ready":true,"restartCount":1}]}}]}
                """)
            case .describe:
                return RuntimeKubernetesReply(output: "Name: web-0")
            case .logs:
                return RuntimeKubernetesReply(output: "ready on :8080")
            case .metrics:
                return RuntimeKubernetesReply(output: "node-1   500m   10%   1Gi   25%")
            case .perform, .useContext, .helm:
                return RuntimeKubernetesReply(output: "[]")
            }
        }

        let config = try await client.config()
        XCTAssertEqual(config, KubeConfig(contexts: ["prod", "staging"], current: "prod"))

        let pods = try await client.list(.pods, context: "prod", namespace: "app")
        XCTAssertEqual(pods.count, 1)
        XCTAssertEqual(pods[0].name, "web-0")
        XCTAssertEqual(pods[0].restarts, 1)

        let secrets = try await client.list(.secrets, context: "prod", namespace: "default")
        XCTAssertEqual(secrets.count, 1)
        XCTAssertEqual(secrets[0].name, "db-secret")

        let describe = try await client.describe(pods[0], context: "prod")
        XCTAssertEqual(describe, "Name: web-0")

        let logs = try await client.logs(pods[0], context: "prod", container: "web")
        XCTAssertEqual(logs, "ready on :8080")

        let sample = try await client.metrics(context: "prod", resource: nil)
        XCTAssertEqual(sample.cpu, 0.5, accuracy: 0.001)
        XCTAssertEqual(sample.memory, 1_073_741_824, accuracy: 1)

        // Helm argument mapping only permits read-only inspection commands.
        XCTAssertEqual(
            try RemoteHelm.translate(["list", "--kube-context=prod", "--namespace=app", "--max=256", "--offset=0", "-o", "json"]),
            .releases(context: "prod", namespace: "app", offset: 0)
        )
        XCTAssertEqual(try RemoteHelm.translate(["repo", "list", "-o", "json"]), .repositories)
        XCTAssertThrowsError(try RemoteHelm.translate(["install", "rel", "bitnami/nginx"]))
    }

    func testKubernetesModelSwitchesBetweenLocalAndRemoteTargets() async throws {
        let local = StubKubernetesClient(contexts: ["local-k3s"], current: "local-k3s", podName: "local-pod")
        let remote = StubKubernetesClient(contexts: ["remote-prod", "remote-stage"], current: "remote-prod", podName: "remote-pod")
        let model = KubernetesModel(
            client: local,
            remoteClientFactory: { _ in remote }
        )

        await model.refreshContexts()
        XCTAssertEqual(model.target, .local)
        XCTAssertEqual(model.context, "local-k3s")
        model.page = .resources(.pods)
        await model.load(model.query)
        XCTAssertEqual(model.resources[.pods]?.first?.name, "local-pod")

        // Switch to a remote runtime target.
        model.selectTarget(.remote("machine-1"))
        XCTAssertEqual(model.target, .remote("machine-1"))
        XCTAssertTrue(model.isRemote)
        XCTAssertTrue(model.resources.isEmpty)
        await model.refreshContexts()
        XCTAssertEqual(model.context, "remote-prod")
        await model.load(model.query)
        XCTAssertEqual(model.resources[.pods]?.first?.name, "remote-pod")

        // Without maintenance permission (read-only remote), switching context changes viewed context without mutating server kubeconfig.
        XCTAssertFalse(model.canMutate)
        await model.switchContext(to: "remote-stage")
        XCTAssertEqual(model.context, "remote-stage")
        XCTAssertEqual(remote.usedContexts, [])

        // Switching back to local restores local client and clears remote state.
        model.selectTarget(.local)
        await model.refreshContexts()
        XCTAssertEqual(model.context, "local-k3s")
    }

    func testRemoteDockerLifecycleMapsInventoryStatsAndLogs() async throws {
        var recordedActions: [RuntimeDockerAction] = []
        let lock = NSLock()
        let lifecycle = RemoteDockerLifecycle(machineID: "machine-1") { command in
            switch command {
            case .status:
                return RuntimeDockerReply(status: RuntimeDockerStatus(
                    installed: true,
                    running: true,
                    clientVersion: "27.3.1",
                    serverVersion: "27.3.1",
                    operatingSystem: "Ubuntu 24.04",
                    architecture: "x86_64",
                    cpus: 8,
                    memoryBytes: 16 * 1_073_741_824
                ))
            case .inventory:
                return RuntimeDockerReply(
                    containers: [
                        RuntimeDockerContainer(
                            id: "abcdef1234567890",
                            name: "rxcode-job-1",
                            image: "ghcr.io/rxtech-lab/runtime:latest",
                            imageID: "sha256:aaa",
                            state: "running",
                            statusText: "Up 12 minutes",
                            ports: "127.0.0.1:8080->80/tcp",
                            createdAt: "2026-12-30T10:00:00Z",
                            mounts: [RuntimeDockerMount(kind: "Named volume", source: "cache", destination: "/cache", readOnly: false)],
                            networks: ["bridge  ·  172.17.0.3"]
                        )
                    ],
                    images: [
                        RuntimeDockerImage(id: "sha256:aaa", repository: "ghcr.io/rxtech-lab/runtime", tag: "latest", digest: "sha256:bbb", size: "512MB")
                    ],
                    volumes: [
                        RuntimeDockerVolume(name: "cache", driver: "local", mountpoint: "/var/lib/docker/volumes/cache/_data")
                    ]
                )
            case .stats:
                return RuntimeDockerReply(stats: [
                    RuntimeDockerStats(
                        id: "abcdef1234567890",
                        cpuPercent: 25.0,
                        memoryUsageBytes: 128 * 1_048_576,
                        memoryLimitBytes: 1_073_741_824,
                        networkRxBytes: 1024,
                        networkTxBytes: 2048,
                        blockReadBytes: 4096,
                        blockWriteBytes: 8192,
                        pids: 5
                    )
                ])
            case .logs(let id, _):
                return RuntimeDockerReply(logs: "logs for \(id)")
            case .action(let action):
                lock.withLock { recordedActions.append(action) }
                return RuntimeDockerReply()
            }
        }

        let status = try XCTUnwrap(await lifecycle.status())
        XCTAssertTrue(status.running)
        XCTAssertEqual(status.server?.version, "27.3.1")
        XCTAssertEqual(status.host?.cpus, 8)

        let inventory = try await lifecycle.inventory()
        XCTAssertEqual(inventory.containers.count, 1)
        XCTAssertEqual(inventory.containers[0].id, "rxcode-job-1")
        XCTAssertEqual(inventory.containers[0].targetID, "abcdef1234567890")
        XCTAssertEqual(inventory.containers[0].statsKey, "abcdef1234567890")
        XCTAssertEqual(inventory.containers[0].publishedPorts, ["127.0.0.1:8080->80/tcp"])
        XCTAssertEqual(inventory.images.count, 1)
        XCTAssertEqual(inventory.volumes.count, 1)
        XCTAssertEqual(inventory.users(of: inventory.volumes[0]).count, 1)

        let samples = try await lifecycle.samples()
        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples[0].id, "abcdef1234567890")
        XCTAssertEqual(samples[0].cpuUtilization, 0.25, accuracy: 0.001)
        XCTAssertEqual(samples[0].numProcesses, 5)

        let logs = try await lifecycle.logs(containerID: "abcdef1234567890")
        XCTAssertEqual(logs, "logs for abcdef1234567890")

        try await lifecycle.perform(.stop(inventory.containers[0]))
        XCTAssertEqual(lock.withLock { recordedActions }, [.stop(id: "abcdef1234567890")])
    }

    func testContainersModelSwitchesBetweenLocalAndRemoteDocker() async throws {
        let localLifecycle = StubContainerLifecycle(containerName: "local-apple")
        let remoteLifecycle = RemoteDockerLifecycle(machineID: "machine-1") { command in
            switch command {
            case .status:
                return RuntimeDockerReply(status: RuntimeDockerStatus(installed: true, running: true, clientVersion: "27.3.1", serverVersion: "27.3.1"))
            case .inventory:
                return RuntimeDockerReply(containers: [
                    RuntimeDockerContainer(id: "remote-cid-1", name: "remote-docker-app", image: "nginx:latest", imageID: "sha256:1", state: "running", statusText: "Up 1m", ports: "")
                ])
            case .logs:
                return RuntimeDockerReply(logs: "remote log output")
            default:
                return RuntimeDockerReply()
            }
        }

        let model = ContainersModel(
            lifecycle: localLifecycle,
            remoteLifecycleFactory: { _ in remoteLifecycle }
        )

        await model.refresh()
        XCTAssertFalse(model.isRemote)
        XCTAssertEqual(model.runtimeTitle, "Apple container")
        XCTAssertEqual(model.inventory.containers.first?.id, "local-apple")

        model.selectTarget(.remote("machine-1"))
        XCTAssertTrue(model.isRemote)
        XCTAssertEqual(model.runtimeTitle, "Docker")
        await model.refresh()
        XCTAssertEqual(model.inventory.containers.first?.id, "remote-docker-app")
        XCTAssertEqual(model.status?.server?.version, "27.3.1")

        let item = try XCTUnwrap(model.inventory.containers.first)
        let logText = try await model.fetchLogs(for: item)
        XCTAssertEqual(logText, "remote log output")
    }
}

private final class StubKubernetesClient: KubernetesClient, @unchecked Sendable {
    let contexts: [String]
    let current: String?
    let podName: String
    private let lock = NSLock()
    private var _usedContexts: [String] = []
    var usedContexts: [String] { lock.withLock { _usedContexts } }

    init(contexts: [String], current: String?, podName: String) {
        self.contexts = contexts
        self.current = current
        self.podName = podName
    }

    func config() async throws -> KubeConfig {
        KubeConfig(contexts: contexts, current: current)
    }

    func useContext(_ name: String) async throws {
        lock.withLock { _usedContexts.append(name) }
    }

    func list(_ kind: KubeKind, context: String, namespace: String?) async throws -> [KubeResource] {
        switch kind {
        case .pods:
            return [KubeResource(
                id: "uid-\(podName)", kind: .pods, name: podName, namespace: "default",
                status: "Running", health: .healthy, detail: "", ready: "1/1", restarts: 0,
                replicas: nil, containers: ["app"], createdAt: Date()
            )]
        case .namespaces:
            return [KubeResource(
                id: "ns-default", kind: .namespaces, name: "default", namespace: nil,
                status: "Active", health: .healthy, detail: "", ready: nil, restarts: nil,
                replicas: nil, containers: [], createdAt: Date()
            )]
        default:
            return []
        }
    }

    func describe(_ resource: KubeResource, context: String) async throws -> String { "" }
    func logs(_ resource: KubeResource, context: String, container: String?) async throws -> String { "" }
    func perform(_ action: KubeAction, on resource: KubeResource, context: String) async throws {}
}

private struct StubContainerLifecycle: ContainerLifecycle {
    let containerName: String

    func inventory() async throws -> ContainerInventory {
        ContainerInventory(
            images: [],
            containers: [
                ManagedContainerInfo(
                    id: containerName,
                    state: "running",
                    reference: ContainerImageReference("nginx:latest")!,
                    digest: "sha256:local",
                    mounts: [],
                    mappings: [],
                    routes: nil
                )
            ]
        )
    }

    func samples() async throws -> [ContainerSample] { [] }
    func perform(_ action: ContainerAction) async throws {}
}
