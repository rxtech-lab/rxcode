import XCTest
@testable import RxCode

@MainActor
final class ContainerCatalogTests: XCTestCase {
    func testReferencesKeepPortsSeparateFromTagsAndRejectOptions() throws {
        XCTAssertEqual(ContainerImageReference("alpine")?.id, "docker.io/library/alpine:latest")
        XCTAssertEqual(ContainerImageReference("org/server:v3")?.id, "docker.io/org/server:v3")
        XCTAssertEqual(ContainerImageReference("localhost:5000/team/api")?.id, "localhost:5000/team/api:latest")
        let pinned = "ghcr.io/org/repo@sha256:" + String(repeating: "f", count: 64)
        XCTAssertEqual(ContainerImageReference(pinned)?.id, pinned)
        for input in ["", "https://host/repo", "--debug", "a/../b", "a:", "a@sha256:123", "a:b c",
                      "user:password@host/image", "localhost:70000/image", "foo//bar", "x?y"] {
            XCTAssertNil(ContainerImageReference(input), input)
        }
    }

    func testMutableTagOnlyComparesKnownDigestsAtTheSameLevel() throws {
        let image = try XCTUnwrap(AppleContainerInventory.images(CatalogRuntime.images).first)
        XCTAssertFalse(image.hasUpdate(.init(digest: nil, platforms: [], variants: [])))
        XCTAssertFalse(image.hasUpdate(.init(digest: "current", platforms: [], variants: [])))
        XCTAssertFalse(image.hasUpdate(.init(digest: "index", platforms: [], variants: ["current"])))
        XCTAssertTrue(image.hasUpdate(.init(digest: "new", platforms: [], variants: [])))
        let pin = try XCTUnwrap(ContainerImageReference("example@sha256:" + String(repeating: "0", count: 64)))
        let pinned = LocalContainerImage(reference: pin, digest: "current", platforms: [], exposedPorts: [])
        XCTAssertFalse(pinned.hasUpdate(.init(digest: "new", platforms: [], variants: [])))
    }

    func testInspectSeparatesMountsAndNetworkSources() async throws {
        let service = AppleContainerLifecycle(runtime: CatalogRuntime(), routes: { ["web": ["web.test → 80"]] })
        let snapshot = try await service.inventory()
        let image = try XCTUnwrap(snapshot.images.first)
        let item = try XCTUnwrap(snapshot.containers.first)
        XCTAssertEqual(image.exposedPorts, ["80/tcp"])
        XCTAssertEqual(item.publishedPorts, ["127.0.0.1:8080 → 80/tcp"])
        XCTAssertEqual(item.routes, ["web.test → 80"])
        XCTAssertEqual(item.mounts.map(\.source), ["data", "/Users/Shared/test"])
        XCTAssertEqual(item.mounts.map(\.kind), ["Named volume", "Bind mount"])
        XCTAssertTrue(item.mounts[1].readOnly)
        XCTAssertTrue(item.needsRecreation(with: image))
    }

    func testPullNeverRestartsOrRecreatesAndRecreateRetainsOriginal() async throws {
        let runtime = CatalogRuntime()
        let service = AppleContainerLifecycle(runtime: runtime)
        let snapshot = try await service.inventory()
        let image = try XCTUnwrap(snapshot.images.first)
        let item = try XCTUnwrap(snapshot.containers.first)
        try await service.perform(.pull(image.reference))
        let afterPull = await runtime.actions
        XCTAssertEqual(afterPull, [["image", "pull", "--progress", "none", image.id]])
        try await service.perform(.recreate(item, with: image, name: "replacement"))
        let afterRecreate = await runtime.actions
        XCTAssertEqual(afterRecreate.count, 2)
        XCTAssertEqual(afterRecreate.last?.first, "create")
        XCTAssertEqual(afterRecreate.last?.last, image.id)
        let command = try XCTUnwrap(afterRecreate.last)
        XCTAssertTrue(command.contains("type=volume,source=data,target=/data"))
        XCTAssertTrue(command.contains("type=bind,source=/Users/Shared/test,target=/test,readonly"))
        XCTAssertTrue(command.contains("127.0.0.1:8080:80/tcp"))
    }

    func testStaleSelectionCannotRemoveRetaggedImage() async throws {
        let runtime = CatalogRuntime()
        let service = AppleContainerLifecycle(runtime: runtime)
        let reference = try XCTUnwrap(ContainerImageReference("nginx"))
        let old = LocalContainerImage(reference: reference, digest: "stale", platforms: [], exposedPorts: [])
        do {
            try await service.perform(.removeImage(old))
            XCTFail("An old confirmation must not delete a different image.")
        } catch is ContainerServiceError {}
        let actions = await runtime.actions
        XCTAssertTrue(actions.isEmpty)
    }

    func testPublishAndRemoveUseExactReferences() async throws {
        let runtime = CatalogRuntime()
        let service = AppleContainerLifecycle(runtime: runtime)
        let snapshot = try await service.inventory()
        let image = try XCTUnwrap(snapshot.images.first)
        let target = try XCTUnwrap(ContainerImageReference("registry.example.com:5443/apps/web:stable"))
        try await service.perform(.publish(image, to: target))
        try await service.perform(.removeImage(image))
        let actions = await runtime.actions
        XCTAssertEqual(actions, [
            ["image", "tag", image.id, target.id],
            ["image", "push", "--progress", "none", target.id],
            ["image", "delete", image.id]
        ])
    }

    func testRecreateRejectsOriginalNameWithoutDestructiveFallback() async throws {
        let runtime = CatalogRuntime()
        let service = AppleContainerLifecycle(runtime: runtime)
        let snapshot = try await service.inventory()
        let item = try XCTUnwrap(snapshot.containers.first)
        let image = try XCTUnwrap(snapshot.images.first)
        XCTAssertNil(item.routes)
        do {
            try await service.perform(.recreate(item, with: image, name: item.id))
            XCTFail("Recreate must keep the original.")
        } catch is ContainerServiceError {}
        let actions = await runtime.actions
        XCTAssertTrue(actions.isEmpty)
    }
}

private actor CatalogRuntime: ContainerRuntime {
    static let images = Data("""
    [{"configuration":{"name":"docker.io/library/nginx:latest","descriptor":{"digest":"current"}},
      "variants":[{"platform":{"os":"linux","architecture":"arm64"},"config":{"config":{"ExposedPorts":{"80/tcp":{}}}}}]}]
    """.utf8)
    static let instances = Data("""
    [{"configuration":{"id":"web","image":{"reference":"nginx:latest","descriptor":{"digest":"previous"}},
      "mounts":[{"source":"/data.img","destination":"/data","options":[],"type":{"volume":{"name":"data"}}},
      {"source":"/Users/Shared/test","destination":"/test","options":["ro"],"type":{"virtiofs":{}}}],
      "publishedPorts":[{"hostAddress":"127.0.0.1","hostPort":8080,"containerPort":80,"proto":"tcp","count":1}]},
      "status":{"state":"stopped"}}]
    """.utf8)
    var actions: [[String]] = []

    func execute(_ arguments: [String]) async throws -> Data {
        if arguments == ["image", "list", "--format", "json"] { return Self.images }
        if arguments == ["list", "--all", "--format", "json"] { return Self.instances }
        actions.append(arguments)
        return Data()
    }
}
