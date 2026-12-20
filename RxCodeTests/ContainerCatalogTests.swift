import SwiftUI
import XCTest
@testable import RxCode

@MainActor
final class ContainerCatalogTests: XCTestCase {
    func testContainerInspectorKeepsSidebarAndListAnchored() async throws {
        let runtime = CatalogRuntime()
        let model = ContainersModel(lifecycle: AppleContainerLifecycle(runtime: runtime),
                                    system: ContainerSystem(runtime: runtime))
        let host = NSHostingController(rootView: ContainersWindow(model: model, section: .stopped))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 1120, height: 740))
        window.orderBack(nil)
        defer { window.close() }

        func tables(in view: NSView) -> [NSTableView] {
            if let table = view as? NSTableView { return [table] }
            return view.subviews.flatMap { tables(in: $0) }
        }
        func frame(_ view: NSView) -> CGRect { view.convert(view.bounds, to: nil) }

        // Let the initial inventory refresh replace the loading view with the list.
        for _ in 0..<50 where model.inventory.containers.isEmpty || model.loading {
            try await Task.sleep(for: .milliseconds(10))
        }
        host.view.layoutSubtreeIfNeeded()
        let lists = tables(in: host.view).sorted { frame($0).minX < frame($1).minX }
        let sidebar = try XCTUnwrap(lists.first)
        let viewport = try XCTUnwrap(lists.dropFirst().first?.enclosingScrollView)
        // AppKit can constrain the initial window to the display when ordering it onscreen.
        let originalContentSize = window.contentRect(forFrameRect: window.frame).size
        let originalSidebar = frame(sidebar)
        let originalList = frame(viewport)

        model.inspect(.container("web"))
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(16))
            XCTAssertEqual(frame(sidebar).minX, originalSidebar.minX, accuracy: 1)
            XCTAssertEqual(frame(sidebar).width, originalSidebar.width, accuracy: 1)
            XCTAssertEqual(frame(viewport).minX, originalList.minX, accuracy: 1)
        }
        XCTAssertEqual(frame(viewport).width, originalList.width - 440, accuracy: 1)
        window.setContentSize(NSSize(width: 880, height: 580))
        host.view.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(frame(viewport).width, 330)
        window.setContentSize(originalContentSize)
        host.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(frame(viewport).width, originalList.width - 440, accuracy: 1)

        model.inspectorPresented = false
        host.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(frame(viewport).width, originalList.width, accuracy: 1)
    }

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

    func testVolumeUsageAndDeletionAreRevalidated() async throws {
        let runtime = CatalogRuntime()
        let service = AppleContainerLifecycle(runtime: runtime)
        let inventory = try await service.inventory()
        let used = try XCTUnwrap(inventory.volumes.first)
        XCTAssertEqual(used.sizeInBytes, 67108864)
        XCTAssertEqual(inventory.users(of: used).map(\.id), ["web"])
        do {
            try await service.perform(.deleteVolume(used))
            XCTFail("Volumes referenced by stopped containers are still in use.")
        } catch is ContainerServiceError {}
        try await service.perform(.createVolume("cache"))
        try await service.perform(.deleteVolume(XCTUnwrap(inventory.volumes.last)))
        let actions = await runtime.actions
        XCTAssertEqual(actions, [["volume", "create", "cache"], ["volume", "delete", "unused"]])
    }

    func testTagsGroupSameDigestAndRejectOverwrite() async throws {
        let runtime = CatalogRuntime()
        let service = AppleContainerLifecycle(runtime: runtime)
        var inventory = try await service.inventory()
        let image = try XCTUnwrap(inventory.images.first)
        let target = try XCTUnwrap(image.reference.tagged("stable"))
        inventory.images.append(.init(reference: target, digest: image.digest, platforms: [], exposedPorts: []))
        XCTAssertEqual(inventory.tags(for: image).map(\.id), [image.id, target.id])
        try await service.perform(.tag(image, as: target))
        do {
            try await service.perform(.tag(image, as: image.reference))
            XCTFail("Tagging must not replace an existing reference.")
        } catch is ContainerServiceError {}
        let actions = await runtime.actions
        XCTAssertEqual(actions, [["image", "tag", image.id, target.id]])
    }

    func testRunWithVolumeLimitsAndLocalPort() async throws {
        let runtime = CatalogRuntime()
        let service = AppleContainerLifecycle(runtime: runtime)
        let inventory = try await service.inventory()
        let image = try XCTUnwrap(inventory.images.first)
        var options = ContainerRunOptions(cpus: "2", memory: "1024", hostPort: "8080", guestPort: "80",
                                          volume: "data", readOnly: true)
        try await service.perform(.run(image, name: "server", options: options))
        let commands = await runtime.actions
        XCTAssertEqual(commands, [["run", "--detach", "--cpus", "2", "--memory", "1024M",
            "--publish", "127.0.0.1:8080:80/tcp", "--mount", "type=volume,source=data,target=/data,readonly",
            "--name", "server", image.id]])
        options.destination = "/data,source=other"
        XCTAssertThrowsError(try options.arguments(in: inventory))
        options.volume = ""
        options.hostPort = "70000"
        XCTAssertThrowsError(try options.arguments(in: inventory))
    }

    func testConsoleCommandsDoNotUseHostShell() throws {
        XCTAssertEqual(try ContainerConsole.exec("web", shell: "/bin/sh"), ["exec", "--interactive", "--tty", "web", "/bin/sh"])
        XCTAssertEqual(try ContainerConsole.logs("web", follow: true, boot: true), ["logs", "-n", "500", "--follow", "--boot", "web"])
        XCTAssertEqual(try ContainerConsole.logs("web", follow: false, boot: false), ["logs", "-n", "500", "web"])
        XCTAssertThrowsError(try ContainerConsole.exec("--debug", shell: "/bin/sh"))
        XCTAssertThrowsError(try ContainerConsole.logs("x; echo", follow: true, boot: false))
    }

    func testResourceSampleAndRuntimeStatus() throws {
        let sample = try JSONDecoder().decode(ContainerSample.self, from: Data("""
        {"id":"web","cpuUtilization":0.625,"memoryUsageBytes":1024,"memoryLimitBytes":4294967296,
         "networkRxBytes":11,"networkTxBytes":12,"blockReadBytes":13,"blockWriteBytes":14,"numProcesses":3}
        """.utf8))
        XCTAssertEqual(sample.cpuUtilization, 0.625)
        XCTAssertEqual(sample.memoryLimitBytes, 4294967296)
        XCTAssertEqual(sample.numProcesses, 3)
        let status = try JSONDecoder().decode(ContainerSystemStatus.self, from: Data("""
        {"client":{"version":"1.7.1"},"server":{"version":"1.7.0"},"status":"running"}
        """.utf8))
        XCTAssertTrue(status.running)
        XCTAssertEqual(status.server?.version, "1.7.0")
        XCTAssertEqual(status.client?.version, "1.7.1")
    }

    func testSystemRestartSequenceAndDockerLoginArguments() async throws {
        let runtime = CatalogRuntime()
        let system = ContainerSystem(runtime: runtime)
        try await system.start(restart: true)
        let actions = await runtime.actions
        XCTAssertEqual(actions, [["system", "stop"], ["system", "start", "--disable-kernel-install"]])
        XCTAssertEqual(try ContainerSystem.loginArguments(for: .docker, username: "local-user"),
                       ["registry", "login", "--username", "local-user", "--password-stdin", "docker.io"])
        XCTAssertThrowsError(try ContainerSystem.loginArguments(for: .docker, username: "--debug"))
    }

    func testRegistrySelectionAndValidation() throws {
        let custom = try XCTUnwrap(RegistryEndpoint("Registry.EXAMPLE.com:5443"))
        XCTAssertEqual(custom.host, "registry.example.com:5443")
        XCTAssertEqual(RegistryEndpoint("registry.example.com:05443"), custom)
        XCTAssertNotNil(RegistryEndpoint("team--registry.example.com"))
        let source = try XCTUnwrap(AppleContainerInventory.images(CatalogRuntime.images).first)
        let target = try XCTUnwrap(ContainerImageReference(custom.qualifying("apps/web:stable")))
        XCTAssertEqual(ContainerAction.publish(source, to: target).transferTarget, target)
        XCTAssertEqual(ContainerAction.pull(target).transferTarget, target)
        XCTAssertNil(ContainerAction.removeImage(source).transferTarget)
        XCTAssertEqual(RegistryEndpoint.all(custom: [custom, .docker], logins: [custom, .github]), [.docker, .github, custom])
        XCTAssertEqual(RegistryEndpoint.all(custom: [], logins: nil), [.docker, .github])
        XCTAssertEqual(custom.qualifying("ghcr.io/org/image:v2"), "registry.example.com:5443/org/image:v2")
        XCTAssertEqual(RegistryEndpoint.github.qualifying("team/server:stable"), "ghcr.io/team/server:stable")
        XCTAssertEqual(RegistryEndpoint.docker.qualifying("localhost:5000/"), "docker.io/")
        XCTAssertEqual(custom.qualifying(""), "registry.example.com:5443/")
        for host in ["", "--debug", "https://ghcr.io", "user@host.test", "org", "a..b", "host:0",
                     "host:65536", "host:443/path", "host.test\n", "x.test?other"] {
            XCTAssertNil(RegistryEndpoint(host), host)
        }
    }

    func testRegistryCredentialsAreScopedAndOnlySentOnStdin() async throws {
        let runtime = CatalogRuntime()
        let system = ContainerSystem(runtime: runtime)
        let custom = try XCTUnwrap(RegistryEndpoint("localhost:5000"))
        let logins = await system.registryLogins()
        XCTAssertEqual(logins, [.docker, .github, custom])
        try await system.login(to: .github, username: "octocat", token: "first-secret")
        try await system.login(to: custom, username: "robot$ci", token: "second-secret")
        try await system.logout(from: custom)
        let actions = await runtime.actions
        let inputs = await runtime.inputs
        XCTAssertEqual(actions, [
            ["registry", "login", "--username", "octocat", "--password-stdin", "ghcr.io"],
            ["registry", "login", "--username", "robot$ci", "--password-stdin", "localhost:5000"],
            ["registry", "logout", "localhost:5000"]
        ])
        XCTAssertEqual(inputs, [Data("first-secret\n".utf8), Data("second-secret\n".utf8)])
        for token in ["", "bad\ninput", "bad\0input"] {
            do {
                try await system.login(to: .docker, username: "test", token: token)
                XCTFail("Invalid token accepted")
            } catch is ContainerServiceError {}
        }
        let after = await runtime.actions
        XCTAssertEqual(after, actions)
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

    var inputs: [Data] = []
    func execute(_ arguments: [String], input: Data?) async throws -> Data {
        if let input { inputs.append(input) }
        if arguments == ["registry", "list", "--quiet"] {
            return Data("registry-1.docker.io\nghcr.io\nlocalhost:5000\ninvalid/path\n".utf8)
        }
        if arguments == ["image", "list", "--format", "json"] { return Self.images }
        if arguments == ["list", "--all", "--format", "json"] { return Self.instances }
        if arguments == ["volume", "list", "--format", "json"] {
            return Data(#"[{"configuration":{"name":"data","sizeInBytes":67108864,"format":"ext4"}},{"configuration":{"name":"unused"}}]"#.utf8)
        }
        actions.append(arguments)
        return Data()
    }
}
