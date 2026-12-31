import Foundation
import RuntimeProtocol
import Testing

@testable import RuntimeHost

@Test func runtimeAdvertisesDockerAndKubernetesCapabilities() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let status = try #require(try await f.runtime.execute(.status).status)
    #expect(status.supports(.docker))
    #expect(status.supports(.kubernetes))
    #expect(status.allows(.docker))
    #expect(status.allows(.kubernetes))
}

@Test func dockerInspectionStatusInventoryStatsLogsAndPermissions() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    _ = try f.client(
        "docker",
        """
        here=$(dirname "$0")
        echo "$*" >> "$here/docker-inspect.log"
        case "$1 $2" in
        "version --format")
            echo "27.3.1"
            ;;
        "info --format")
            echo '{"ServerVersion":"27.3.1","OperatingSystem":"Ubuntu 24.04 LTS","Architecture":"x86_64","NCPU":8,"MemTotal":17179869184}'
            ;;
        "container ls")
            echo '{"id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","name":"web-1","state":"running","status":"Up 2 hours","image":"nginx:1.27","ports":"0.0.0.0:8080->80/tcp"}'
            echo '{"id":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","name":"worker-1","state":"exited","status":"Exited (0) 5 minutes ago","image":"redis:7","ports":""}'
            ;;
        "image ls")
            echo '{"id":"sha256:1111","repository":"nginx","tag":"1.27","digest":"sha256:2222","size":"188MB"}'
            ;;
        "volume ls")
            echo '{"name":"pgdata","driver":"local","mountpoint":"/var/lib/docker/volumes/pgdata/_data"}'
            ;;
        "container inspect")
            cat <<'JSON'
        [
          {
            "Id": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "Image": "sha256:1111",
            "Created": "2026-12-30T10:00:00Z",
            "Mounts": [
              {"Type": "volume", "Name": "pgdata", "Source": "/var/lib/docker/volumes/pgdata/_data", "Destination": "/data", "RW": true},
              {"Type": "bind", "Source": "/srv/app", "Destination": "/app", "RW": false}
            ],
            "NetworkSettings": {
              "Networks": {
                "bridge": {"IPAddress": "172.17.0.2"}
              }
            }
          }
        ]
        JSON
            ;;
        "container stats")
            echo '{"id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","cpu":"12.5%","memory":"256MiB / 2GiB","network":"1.5MB / 500kB","disk":"10MB / 2MB","pids":"7"}'
            ;;
        "container logs")
            echo "line 1"
            echo "line 2"
            ;;
        "container restart"|"container stop"|"container start"|"container rm"|"image pull"|"image rm"|"volume create"|"volume rm")
            echo "ok"
            ;;
        *)
            echo "unexpected: $*" >&2
            exit 1
            ;;
        esac
        """
    )

    // Register a read-only device (status only) and a maintainer device.
    let viewer = RuntimeIdentity()
    let admin = RuntimeIdentity()
    let inviteViewer = try await f.runtime.invite(direct: URL(string: "http://127.0.0.1:1"), relay: nil)
    _ = try await f.runtime.handle(viewer.seal(RuntimeCommand.join(invitation: inviteViewer.id, proof: inviteViewer.proof(for: viewer.id)), to: f.runtime.identity.id, request: UUID()))
    let viewerCode = try #require(await f.runtime.pending(inviteViewer.id))
    try await f.runtime.confirm(inviteViewer.id, code: viewerCode, permissions: [.status])

    let inviteAdmin = try await f.runtime.invite(direct: URL(string: "http://127.0.0.1:1"), relay: nil)
    _ = try await f.runtime.handle(admin.seal(RuntimeCommand.join(invitation: inviteAdmin.id, proof: inviteAdmin.proof(for: admin.id)), to: f.runtime.identity.id, request: UUID()))
    let adminCode = try #require(await f.runtime.pending(inviteAdmin.id))
    try await f.runtime.confirm(inviteAdmin.id, code: adminCode, permissions: [.status, .maintenance])

    // Read-only viewer can inspect status, inventory, stats, and logs.
    let statusReply = try await f.runtime.execute(.docker(.status), device: viewer.id)
    let status = try #require(statusReply.docker?.status)
    #expect(status.installed)
    #expect(status.running)
    #expect(status.clientVersion == "27.3.1")
    #expect(status.serverVersion == "27.3.1")
    #expect(status.operatingSystem == "Ubuntu 24.04 LTS")
    #expect(status.cpus == 8)

    let invReply = try await f.runtime.execute(.docker(.inventory), device: viewer.id)
    let containers = try #require(invReply.docker?.containers)
    #expect(containers.count == 2)
    #expect(containers[0].name == "web-1")
    #expect(containers[0].mounts.count == 2)
    #expect(containers[0].mounts[0].kind == "Named volume")
    #expect(containers[0].mounts[0].source == "pgdata")
    #expect(containers[0].mounts[1].readOnly)
    #expect(containers[0].networks == ["bridge  ·  172.17.0.2"])
    #expect(invReply.docker?.images?.count == 1)
    #expect(invReply.docker?.volumes?.first?.name == "pgdata")

    let statsReply = try await f.runtime.execute(.docker(.stats), device: viewer.id)
    let sample = try #require(statsReply.docker?.stats?.first)
    #expect(sample.cpuPercent == 12.5)
    #expect(sample.memoryUsageBytes == 256 * 1_048_576)
    #expect(sample.memoryLimitBytes == 2 * 1_073_741_824)
    #expect(sample.pids == 7)

    let logsReply = try await f.runtime.execute(
        .docker(.logs(containerID: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", tail: 100)),
        device: viewer.id
    )
    #expect(logsReply.docker?.logs?.contains("line 2") == true)

    // Read-only viewer cannot mutate containers.
    await #expect(throws: RuntimeFailure.self) {
        _ = try await f.runtime.execute(
            .docker(.action(.restart(id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"))),
            device: viewer.id
        )
    }

    // Maintainer can perform validated actions.
    _ = try await f.runtime.execute(
        .docker(.action(.restart(id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"))),
        device: admin.id
    )
}

@Test func kubernetesInspectionSecretsSafetyActionsAndHelm() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    _ = try f.client(
        "kubectl",
        """
        here=$(dirname "$0")
        echo "$*" >> "$here/kubectl.log"
        case "$1 $2" in
        "config view")
            printf 'prod\\000prod\\000staging\\000'
            ;;
        "get pods")
            echo '{"items":[{"metadata":{"name":"api-1","namespace":"default","uid":"uid-1"},"spec":{"containers":[{"name":"app","image":"nginx:1.27"}]},"status":{"phase":"Running","containerStatuses":[{"ready":true,"restartCount":0}]}}]}'
            ;;
        "get secrets")
            # Must always be requested via jsonpath metadata query, never -o json.
            for arg in "$@"; do
                if [ "$arg" = "json" ]; then
                    echo "full json requested for secrets!" >&2
                    exit 99
                fi
            done
            printf 'db-pass\\000default\\000sec-1\\0002026-12-30T10:00:00Z\\000\\000Secret\\000'
            ;;
        "get deployments/web")
            printf 'dep-uid-1'
            ;;
        "describe pods/api-1")
            echo "Name: api-1"
            ;;
        "logs pods/api-1")
            echo "started server"
            ;;
        "top nodes")
            echo "node-1   250m   5%   512Mi   10%"
            ;;
        "scale deployments/web")
            echo "deployment.apps/web scaled"
            ;;
        *)
            echo "unexpected kubectl: $*" >&2
            exit 1
            ;;
        esac
        """
    )
    _ = try f.client(
        "helm",
        """
        case "$1" in
        list)
            echo '[{"name":"ingress","namespace":"kube-system","chart":"ingress-nginx-4.11.0","status":"deployed"}]'
            ;;
        repo)
            echo '[{"name":"bitnami","url":"https://charts.bitnami.com/bitnami"}]'
            ;;
        *)
            echo "[]"
            ;;
        esac
        """
    )

    let configReply = try await f.runtime.execute(.kubernetes(.config))
    #expect(configReply.kubernetes?.contexts == ["prod", "staging"])
    #expect(configReply.kubernetes?.currentContext == "prod")

    let podsReply = try await f.runtime.execute(
        .kubernetes(.list(kind: "pods", context: "prod", namespace: "default", metadataOnly: false, isNamespaced: true))
    )
    #expect(podsReply.kubernetes?.output?.contains("api-1") == true)

    // Even if a client passes metadataOnly: false for secrets, the host enforces metadata-only jsonpath.
    let secretsReply = try await f.runtime.execute(
        .kubernetes(.list(kind: "secrets", context: "prod", namespace: "default", metadataOnly: false, isNamespaced: true))
    )
    #expect(secretsReply.kubernetes?.output?.contains("db-pass") == true)

    // Describing secrets is always refused.
    await #expect(throws: RuntimeFailure.self) {
        _ = try await f.runtime.execute(.kubernetes(.describe(kind: "secrets", name: "db-pass", context: "prod", namespace: "default")))
    }

    let describeReply = try await f.runtime.execute(
        .kubernetes(.describe(kind: "pods", name: "api-1", context: "prod", namespace: "default"))
    )
    #expect(describeReply.kubernetes?.output?.contains("Name: api-1") == true)

    let logsReply = try await f.runtime.execute(
        .kubernetes(.logs(pod: "api-1", context: "prod", namespace: "default", container: "app"))
    )
    #expect(logsReply.kubernetes?.output?.contains("started server") == true)

    let metricsReply = try await f.runtime.execute(
        .kubernetes(.metrics(context: "prod", nodes: true, resourceName: nil, selector: nil, namespace: nil))
    )
    #expect(metricsReply.kubernetes?.output?.contains("node-1") == true)

    // Scaling requires matching UID.
    await #expect(throws: RuntimeFailure.self) {
        _ = try await f.runtime.execute(
            .kubernetes(.perform(action: .scale(replicas: 3, currentReplicas: 1), kind: "deployments", name: "web", uid: "wrong-uid", context: "prod", namespace: "default"))
        )
    }
    _ = try await f.runtime.execute(
        .kubernetes(.perform(action: .scale(replicas: 3, currentReplicas: 1), kind: "deployments", name: "web", uid: "dep-uid-1", context: "prod", namespace: "default"))
    )

    let helmReleases = try await f.runtime.execute(.kubernetes(.helm(.releases(context: "prod", namespace: nil, offset: 0))))
    #expect(helmReleases.kubernetes?.output?.contains("ingress") == true)

    let helmRepos = try await f.runtime.execute(.kubernetes(.helm(.repositories)))
    #expect(helmRepos.kubernetes?.output?.contains("bitnami") == true)
}
