import XCTest
import RxCodeCore
import RxCodeDesignKit
@testable import RxCode

@MainActor
final class StudioServicesTests: XCTestCase {
    private typealias Object = [String: Any]

    private func scope() throws -> StudioServiceScope {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return .init(root: root, planID: UUID())
    }

    private func packet(_ op: String, _ args: Object = [:], version: String = "") throws -> Data {
        try JSONSerialization.data(withJSONObject: ["op": op, "args": args, "version": version])
    }

    private func reply(_ data: Data) throws -> Object {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
    }

    private func titles(_ data: Data) throws -> [String] {
        let value = try XCTUnwrap(try reply(data)["value"] as? Object)
        let rows = try XCTUnwrap(value["rows"] as? [Object])
        return rows.compactMap { ($0["values"] as? Object)?["title"] as? String }
    }

    private func library(_ scope: StudioServiceScope) async throws -> StudioServicesModel {
        let model = StudioServicesModel(scope: scope)
        await model.refresh()
        XCTAssertTrue(model.version("database").isEmpty)
        try await model.setEnabled("database", true)
        try await model.call("database.create", ["table": "books", "columns": [["name": "id", "type": "INTEGER", "primary": true], ["name": "title", "type": "TEXT"]]])
        try await model.call("database.insert", ["table": "books", "values": ["title": "Baseline"]])
        try await model.call("database.baseline")
        return model
    }

    #if DEBUG
    func testResetSerializesAdmittedWritesAndRejectsDelayedSaves() async throws {
        let scope = try scope()
        let model = try await library(scope)
        let editor = await StudioServices.shared.editor(for: scope)
        let preview = try await StudioServices.shared.launch(scope: scope, verification: false)
        let original = model.version("database")
        let insert = try packet("database.insert", ["table": "books", "values": ["title": "Before reset"]], version: original)
        let read = try packet("database.rows", ["table": "books"])
        let admitted = expectation(description: "Admitted write")
        let proceed = DispatchSemaphore(value: 0)
        editor.onAdmission.withLock { hook in
            hook = { op in
                if op == "database.insert" {
                    admitted.fulfill()
                    _ = proceed.wait(timeout: .now() + 10)
                }
            }
        }
        let busy = Task { await preview.call(insert) }
        await fulfillment(of: [admitted], timeout: 5)
        editor.onAdmission.withLock { $0 = nil }
        let (delayed, release) = AsyncStream<Void>.makeStream()
        let retry = Task {
            for await _ in delayed { break }
            return await preview.call(insert)
        }
        let reset = Task { try await model.call("database.reset"); await model.refresh() }
        await Task.yield()
        proceed.signal()
        let written = try reply(await busy.value)
        XCTAssertEqual(written["ok"] as? Bool, true)
        try await reset.value
        XCTAssertNotEqual(original, model.version("database"))
        release.finish()
        let rejected = try reply(await retry.value)
        XCTAssertEqual(rejected["code"] as? String, "stale")
        let baseline = try titles(await preview.call(read))
        XCTAssertEqual(baseline, ["Baseline"])
        let grid = try titles(await editor.execute(read))
        XCTAssertEqual(grid, baseline)
        let fresh = try packet("database.insert", ["table": "books", "values": ["title": "Fresh"]], version: model.version("database"))
        let result = try reply(await preview.call(fresh))
        XCTAssertEqual(result["ok"] as? Bool, true)
        let current = model.version("database")
        try Data("invalid".utf8).write(to: scope.directory.appending(path: "baseline.sqlite"))
        do { try await model.call("database.reset"); XCTFail("Corrupt baseline was accepted") } catch {}
        await model.refresh()
        XCTAssertEqual(model.version("database"), current)
        let reopened = await StudioServices().editor(for: scope)
        let persisted = try titles(await reopened.execute(read))
        XCTAssertEqual(persisted, ["Baseline", "Fresh"])
        await preview.close()
    }
    #endif

    func testIsolatedPlansVerificationAndRevocation() async throws {
        let scope = try scope()
        let model = try await library(scope)
        let service = StudioServices.shared
        let read = try packet("database.rows", ["table": "books"])
        try await model.call("database.insert", ["table": "books", "values": ["title": "Working"]])
        let working = try await service.launch(scope: scope, verification: false)
        for other in [StudioServiceScope(root: scope.root, planID: UUID()),
                      StudioServiceScope(root: scope.root.appending(path: "workspace"), planID: scope.planID)] {
            let session = try await service.launch(scope: other, verification: false)
            for body in [read, try packet("database.insert", ["planID": scope.planID.uuidString], version: model.version("database"))] {
                let response = try reply(await session.call(body))
                XCTAssertEqual(response["code"] as? String, "disabled")
            }
            await session.close()
        }
        let verification = try await service.launch(scope: scope, verification: true)
        let seed = try titles(await verification.call(read))
        XCTAssertEqual(seed, ["Baseline"])
        let settings = try reply(await verification.call(packet("services")))["value"] as? [String: String]
        let version = try XCTUnwrap(settings?["database"])
        let result = try reply(await verification.call(packet("database.insert",
            ["table": "books", "values": ["title": "Verification only"]], version: version)))
        XCTAssertEqual(result["ok"] as? Bool, true)
        for blocked in ["database.import", "database.reset", "users.list", "cache.choose", "cache.clear"] {
            let response = try reply(await working.call(packet(blocked)))
            XCTAssertEqual(response["code"] as? String, "forbidden")
        }
        await verification.close()
        let expired = try reply(await verification.call(read))
        XCTAssertEqual(expired["code"] as? String, "revoked")
        let files = try FileManager.default.contentsOfDirectory(atPath: scope.directory.appending(path: "Verification").path)
        XCTAssertTrue(files.isEmpty)
        let live = try titles(await working.call(read))
        XCTAssertEqual(live, ["Baseline", "Working"])
        await working.close()
    }

    func testTestUserSignInAndRevocation() async throws {
        let scope = try scope()
        let model = StudioServicesModel(scope: scope)
        try await model.setEnabled("users", true)
        let session = try await StudioServices.shared.launch(scope: scope, verification: false)
        let avatar = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        let user = ["username": "Ada", "password": "test-password", "avatar": avatar]
        try await model.call("users.create", user)
        do { try await model.call("users.create", user); XCTFail("Duplicate was accepted") } catch {}
        let stored = try String(contentsOf: scope.directory.appending(path: "accounts.json"), encoding: .utf8)
        XCTAssertFalse(stored.contains("test-password"))
        let version = model.version("users")
        let wrong = try reply(await session.call(packet("users.signIn", ["username": "Ada", "password": "bad"], version: version)))
        XCTAssertEqual(wrong["code"] as? String, "invalidCredentials")
        for action in ["signOut", "update", "delete", "reset"] {
            let password = action == "delete" ? "changed" : "test-password"
            let signed = try reply(await session.call(packet("users.signIn", ["username": "Ada", "password": password], version: version)))
            let profile = try XCTUnwrap(signed["value"] as? [String: String])
            XCTAssertEqual(profile["avatar"], avatar)
            XCTAssertNil(profile["digest"])
            let current = try reply(await session.call(packet("users.current")))
            XCTAssertEqual(current["value"] as? [String: String], profile)
            let accounts = try await model.call("users.list") as? [[String: String]]
            var edit = try XCTUnwrap(accounts?.first)
            edit["password"] = "changed"
            switch action {
            case "signOut": _ = try await session.call(packet("users.signOut", version: version))
            case "update": try await model.call("users.update", edit)
            case "delete":
                try await model.call("users.delete", edit)
                try await model.call("users.create", user)
            default: try await model.call("users.reset")
            }
            let expired = try reply(await session.call(packet("users.current")))
            XCTAssertEqual(expired["code"] as? String, "expiredSession")
        }
        await session.close()
    }

    func testQuickAndPlayerServiceActions() async throws {
        let scope = try scope()
        _ = try await library(scope)
        let session = try await StudioServices.shared.launch(scope: scope, verification: false)
        let launch = DesignPlayerRequest(plan: scope.planID, version: UUID())
        let documents = scope.root.appending(path: "Documents")
        try FileManager.default.createDirectory(at: documents.appending(path: "Designs"), withIntermediateDirectories: true)
        try JSONEncoder().encode(DesignPlayerRequest.Display(loaded: launch, screenID: "a"))
            .write(to: DesignPlayerRequest.displayFile(in: documents))
        let host = DesignPlayerChannel(launch, documents: documents)
        let player = DesignPlayerChannel(launch, documents: documents)
        let task = Task { try await host.serve { await session.call($0) } }
        defer { task.cancel() }
        let read = DesignMock.Action.service(op: "database.rows", args: ["table": "books"], key: "result")
        let mock = DesignMock(title: "Books", startScreenID: "a",
                              screens: [.init(id: "a", name: "Books", root: .init(id: "load", kind: .button, actions: [read]))],
                              initialState: ["result": .null])
        let loaded = try DesignMock.load(JSONEncoder().encode(mock))
        XCTAssertTrue(loaded.usesServices)
        for simulator in [false, true] {
            let runtime = DesignRuntime(loaded)
            try await runtime.connect { data in
                if simulator { return try await player.call(data) }
                return await session.call(data)
            }
            runtime.run([read])
            for _ in 0..<100 where runtime.state["result"] == .null { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertEqual(runtime.state["result"]?["value"]?["rows"]?[0]?["values"]?["title"], "Baseline")
            runtime.disconnect()
        }
        await session.close()
    }
}

private actor StudioLifecycleFixture: ContainerLifecycle {
    private var current: ContainerInventory
    private(set) var actions = [String]()
    init(image: LocalContainerImage) { current = .init(images: [image]) }
    func inventory() -> ContainerInventory { current }
    func samples() -> [ContainerSample] { [] }

    func perform(_ action: ContainerAction) throws {
        actions.append(action.title)
        switch action {
        case .createVolume(let name):
            current.volumes = [.init(name: name, driver: nil, format: nil, creationDate: nil, sizeInBytes: nil)]
        case .run(let image, let name, let options):
            let mount = ContainerMount(kind: "Named volume", source: options.volume, destination: options.destination, readOnly: false)
            let port = ContainerPortMapping(hostAddress: "127.0.0.1", proto: "tcp", hostPort: UInt16(options.hostPort)!,
                                            containerPort: UInt16(options.guestPort)!, count: nil)
            current.containers = [.init(id: name, state: "running", reference: image.reference, digest: image.digest,
                                        mounts: [mount], mappings: [port], routes: nil)]
        case .stop(let item), .start(let item), .restart(let item):
            current.containers = [.init(id: item.id, state: item.running && action.title == "Stop Container" ? "stopped" : "running",
                                        reference: item.reference, digest: item.digest, mounts: item.mounts, mappings: item.mappings, routes: nil)]
        case .delete: current.containers.removeAll()
        case .deleteVolume: current.volumes.removeAll()
        default: throw ContainerServiceError("Unexpected action")
        }
    }
}

extension StudioServicesTests {
    func testContainerLifecycleRetainsPlanVolumeUntilRemoval() async throws {
        let scope = try scope()
        let image = LocalContainerImage(reference: try XCTUnwrap(ContainerImageReference("example/api:latest")),
                                        digest: "abc", platforms: [], exposedPorts: [])
        let config = StudioContainer(id: UUID(), name: "API", image: image.id, host: 59480, guest: 8080, destination: "/data")
        let lifecycle = StudioLifecycleFixture(image: image)
        let services = StudioContainers(lifecycle: lifecycle)
        try await services.add(config, in: scope)
        let restored = try await StudioContainers(lifecycle: lifecycle).list(scope)
        XCTAssertEqual(restored.first?.id, config.id)
        try await services.run(.start, id: config.id, in: scope)
        try await services.run(.restart, id: config.id, in: scope)
        try await services.run(.stop, id: config.id, in: scope)
        try await services.run(.start, id: config.id, in: scope)
        let inventory = await lifecycle.inventory()
        XCTAssertEqual(inventory.volumes.map(\.name), [config.volume])
        XCTAssertTrue(config.instance(in: inventory)?.running == true)
        let actions = await lifecycle.actions
        XCTAssertEqual(actions, ["Create Volume", "Run Container", "Restart Container", "Stop Container", "Start Container"])
        do { try await services.run(.remove, id: config.id, in: scope); XCTFail("Removed a running service") } catch {}
        try await services.run(.stop, id: config.id, in: scope)
        try await services.run(.remove, id: config.id, in: scope)
        let removed = await lifecycle.inventory()
        XCTAssertTrue(removed.volumes.isEmpty && removed.containers.isEmpty)
    }
}
