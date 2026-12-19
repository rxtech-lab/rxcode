import XCTest
@testable import RxCode

final class KubeResourceTests: XCTestCase {
    private func item(_ kind: KubeKind, _ json: String) throws -> KubeResource {
        let list = Data(#"{"items":[\#(json)]}"#.utf8)
        let items = try KubeResource.decode(list, kind: kind)
        return try XCTUnwrap(items.first)
    }

    func testPodPreservesIdentityAndDetectsCrashLoopsInRunningPhase() throws {
        let pod = try item(.pods, """
        {"metadata":{"name":"web","namespace":"dev","uid":"uid-1","creationTimestamp":"2026-12-17T20:30:00Z"},
         "spec":{"nodeName":"node-a","containers":[{"name":"app"},{"name":"proxy"}],"initContainers":[{"name":"setup"}]},
         "status":{"phase":"Running","podIP":"10.0.0.1",
                   "initContainerStatuses":[{"restartCount":1,"state":{"terminated":{"reason":"Completed"}}}],
                   "containerStatuses":[{"ready":true},{"ready":false,"restartCount":3,
                                         "state":{"waiting":{"reason":"CrashLoopBackOff"}}}]}}
        """)
        XCTAssertEqual(pod.id, "uid-1")
        XCTAssertEqual(pod.namespace, "dev")
        XCTAssertEqual(pod.ready, "1/2")
        XCTAssertEqual(pod.restarts, 4)
        XCTAssertEqual(pod.status, "CrashLoopBackOff")
        XCTAssertEqual(pod.health, .failed)
        XCTAssertEqual(pod.containers, ["app", "proxy", "setup"])
        XCTAssertEqual(pod.detail, "node-a · 10.0.0.1")
        XCTAssertNotNil(pod.createdAt)
    }

    func testReadinessConditionsAndTerminationOverrideRunningPhase() throws {
        let pod = try item(.pods, """
        {"metadata":{"name":"api","namespace":"dev"},"spec":{"containers":[{"name":"api"}]},
         "status":{"phase":"Running","containerStatuses":[{"ready":true}],"conditions":[{"type":"Ready","status":"False"}]}}
        """)
        XCTAssertEqual(pod.health, .warning)
        let terminating = try item(.pods, """
        {"metadata":{"name":"api","namespace":"prod","deletionTimestamp":"2026-12-17T20:30:00Z"},
         "status":{"phase":"Running","containerStatuses":[{"ready":true}]}}
        """)
        XCTAssertNotEqual(pod.id, terminating.id)
        XCTAssertEqual(terminating.status, "Terminating")
    }

    func testImagesStayWithTheirContainerWhenAnImageIsMissing() throws {
        let pod = try item(.pods, """
        {"metadata":{"name":"api"},"spec":{
          "containers":[{"name":"app"},{"name":"proxy","image":"proxy:1"}],
          "initContainers":[{"name":"setup","image":"setup:2"}],
          "ephemeralContainers":[{"name":"debug","image":"debug:3"}]}}
        """)
        XCTAssertEqual(pod.containers, ["app", "proxy", "setup", "debug"])
        XCTAssertEqual(pod.imagesByContainer, ["proxy": "proxy:1", "setup": "setup:2", "debug": "debug:3"])

        let deployment = try item(.deployments, """
        {"metadata":{"name":"api"},"spec":{"template":{"spec":{
          "containers":[{"name":"app","image":"app:1"}],"initContainers":[{"name":"setup","image":"setup:2"}]}}}}
        """)
        XCTAssertEqual(deployment.containers, ["app", "setup"])
        XCTAssertEqual(deployment.imagesByContainer, ["app": "app:1", "setup": "setup:2"])
    }

    func testDesiredReplicasOnlyForScalableWorkloads() throws {
        let deployment = try item(.deployments, """
        {"metadata":{"name":"api"},"spec":{"replicas":4},"status":{"replicas":3,"readyReplicas":2,
         "conditions":[{"type":"Progressing","status":"False","reason":"ProgressDeadlineExceeded"}]}}
        """)
        XCTAssertEqual(deployment.replicas, 4)
        XCTAssertEqual(deployment.ready, "2/4")
        XCTAssertEqual(deployment.health, .failed)
        let stopped = try item(.statefulsets, #"{"metadata":{"name":"cache"},"spec":{"replicas":0}}"#)
        XCTAssertEqual(stopped.health, .neutral)
        XCTAssertEqual(stopped.replicas, 0)
        let daemon = try item(.daemonsets, """
        {"metadata":{"name":"agent"},"status":{"desiredNumberScheduled":3,"numberReady":3}}
        """)
        XCTAssertEqual(daemon.ready, "3/3")
        XCTAssertEqual(daemon.health, .healthy)
        XCTAssertNil(daemon.replicas)
    }

    func testClustersAndBatchResources() throws {
        for kind: KubeKind in [.nodes, .namespaces, .clusterroles, .persistentvolumes, .storageclasses, .gatewayclasses] {
            XCTAssertFalse(kind.isNamespaced)
        }
        for kind: KubeKind in [.roles, .secrets, .resourceclaims, .replicasets, .gateways] {
            XCTAssertTrue(kind.isNamespaced)
        }
        let node = try item(.nodes, """
        {"metadata":{"name":"worker"},"spec":{"unschedulable":true},
         "status":{"conditions":[{"type":"Ready","status":"True"}],"nodeInfo":{"kubeletVersion":"v1.34.0"}}}
        """)
        XCTAssertEqual(node.status, "Cordoned")
        XCTAssertEqual(node.detail, "v1.34.0")
        let job = try item(.jobs, """
        {"metadata":{"name":"backup"},"spec":{"completions":2},"status":{"active":1,"succeeded":1}}
        """)
        XCTAssertEqual(job.ready, "1/2")
        let cron = try item(.cronjobs, """
        {"metadata":{"name":"backup"},"spec":{"schedule":"0 0 * * *","suspend":true},"status":{"active":[]}}
        """)
        XCTAssertEqual(cron.status, "Suspended")
        XCTAssertEqual(cron.detail, "0 0 * * *")
    }

    func testNetworkStorageAndWarningEvents() throws {
        let service = try item(.services, """
        {"metadata":{"name":"ui"},"spec":{"type":"LoadBalancer","clusterIP":"10.0.0.2","ports":[{"port":443}]},
         "status":{"loadBalancer":{"ingress":[{"hostname":"ui.example.com"}]}}}
        """)
        XCTAssertEqual(service.detail, "ui.example.com · 10.0.0.2 · 443/TCP")
        let ingress = try item(.ingresses, #"{"metadata":{"name":"web"},"spec":{"rules":[{"host":"example.com"}]}}"#)
        XCTAssertEqual(ingress.detail, "example.com")
        let claim = try item(.persistentvolumeclaims, """
        {"metadata":{"name":"data"},"spec":{"storageClassName":"fast"},"status":{"phase":"Bound","capacity":{"storage":"2Gi"}}}
        """)
        XCTAssertEqual(claim.detail, "2Gi · fast")
        let event = try item(.events, """
        {"metadata":{"name":"test.1","creationTimestamp":"2026-12-17T20:30:00.123Z"},
         "type":"Warning","reason":"BackOff","note":"Unable to pull image"}
        """)
        XCTAssertNotNil(event.createdAt)
        XCTAssertEqual(event.status, "BackOff")
        XCTAssertEqual(event.health, .warning)
        XCTAssertEqual(event.detail, "Unable to pull image")
    }

    func testEmptyAndMalformedListsAreDistinct() throws {
        XCTAssertEqual(try KubeResource.decode(Data(#"{"items":[]}"#.utf8), kind: .pods), [])
        XCTAssertThrowsError(try KubeResource.decode(Data(#"{"message":"forbidden"}"#.utf8), kind: .pods))
        XCTAssertThrowsError(try item(.pods, #"{"metadata":{}}"#))
    }

    func testEventsSortByLastOccurrenceWhilePreservingCreationTime() throws {
        let events = try KubeResource.decode(Data("""
        {"items":[
          {"metadata":{"name":"created","creationTimestamp":"2026-12-17T13:00:00Z"}},
          {"metadata":{"name":"series","creationTimestamp":"2026-12-17T10:00:00Z"},
           "eventTime":"2026-12-17T10:00:00Z","series":{"lastObservedTime":"2026-12-17T16:00:00.123456Z"}},
          {"metadata":{"name":"core"},"lastTimestamp":"2026-12-17T16:00:00Z"},
          {"metadata":{"name":"singleton"},"eventTime":"2026-12-17T14:00:00Z"},
          {"metadata":{"name":"legacy"},"deprecatedLastTimestamp":"2026-12-17T15:00:00Z"},
          {"metadata":{"name":"unknown"}}
        ]}
        """.utf8), kind: .events)
        XCTAssertEqual(events.map(\.name), ["series", "core", "legacy", "singleton", "created", "unknown"])
        XCTAssertEqual(events.first?.createdAt?.ISO8601Format(), "2026-12-17T10:00:00Z")
        XCTAssertGreaterThan(try XCTUnwrap(events.first?.lastObservedAt), try XCTUnwrap(events[1].lastObservedAt))
    }
}
