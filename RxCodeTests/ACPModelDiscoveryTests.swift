import AgentManagementUI
import Foundation
import RxAgentClients
import RxCodeCore
import XCTest
@testable import RxCode

@MainActor
final class ACPModelDiscoveryTests: XCTestCase {
    private func makeState(in directory: URL, persistence: MockAppStatePersistence) -> AppState {
        let store = ACPClientStore(file: directory.appendingPathComponent("clients.json"),
                                   service: "test.acp.\(UUID().uuidString)")
        return AppState(core: AppCore(), persistence: persistence,
                        agentClientManager: AgentClientManager(store: store), startBackgroundServices: false)
    }

    private func fixture() -> ACPClientProfile {
        let script = #"""
        import json, sys
        for line in sys.stdin:
            request = json.loads(line)
            method = request.get("method")
            if method == "initialize":
                result = {"protocolVersion": 1}
            elif method == "session/new":
                result = {"sessionId": "probe", "configOptions": [
                    {"category": "model", "id": "model", "type": "select", "currentValue": "vendor/one",
                     "options": [{"group": "vendor", "name": "Vendor", "options": [
                         {"value": "vendor/one", "name": "Vendor / One", "description": "Fast"},
                         {"value": "vendor/two", "name": "Vendor / Two"}]}]},
                    {"category": "thought_level", "id": "effort", "type": "select",
                     "options": [{"value": "high", "name": "High"}]}]}
            elif method == "session/set_config_option":
                result = {"configOptions": []}
            else:
                sys.exit(2)
            print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
        """#
        return ACPClientProfile(installation: ACPInstallation(
            id: "fixture", registryID: "opencode", version: "1", name: "Fixture",
            launch: .binary(path: "/usr/bin/python3", args: ["-u", "-c", script])
        ))
    }

    func testComposerResolvesRegistryReadinessWithoutChangingSessionID() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = makeState(in: directory, persistence: MockAppStatePersistence())
        let manager = state.agentClientManager
        var profile = fixture()
        try manager.saveProfile(profile)

        let selection = try XCTUnwrap(state.acpSelectionParts(for: "fixture::vendor/one"))
        let clientID = state.sdkClientID(for: .acp, acpClientID: selection.clientId)
        XCTAssertEqual(clientID, .acp("opencode"))
        XCTAssertEqual(manager.readiness(for: clientID).state, .ready)
        let context = state.executionContext(for: .acp, acpClientID: selection.clientId, cwd: directory.path)
        XCTAssertEqual(context.clientID, "fixture")

        profile.enabled = false
        try manager.saveProfile(profile)
        XCTAssertEqual(manager.readiness(for: clientID).state, .disabled)
        let missingID = state.sdkClientID(for: .acp, acpClientID: "missing")
        XCTAssertEqual(manager.readiness(for: missingID).state, .notInstalled)
    }

    func testComposerUsesProfileIDForCustomClient() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = makeState(in: directory, persistence: MockAppStatePersistence())
        let profile = ACPClientProfile(installation: ACPInstallation(
            id: "custom", registryID: nil, name: "Custom", launch: .custom(command: "my-client", args: [])
        ))
        try state.agentClientManager.saveProfile(profile)
        let clientID = state.sdkClientID(for: .acp, acpClientID: profile.id)
        XCTAssertEqual(state.agentClientManager.readiness(for: clientID).state, .ready)
        XCTAssertEqual(state.sdkClientID(for: .acp, acpClientID: "agy"), .antigravity)
    }

    func testInstallDiscoversModelsBeforeFirstTurnAndPersistsLevels() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let persistence = MockAppStatePersistence()
        let state = makeState(in: directory, persistence: persistence)
        await state.syncFromAgentClientManager()
        try state.agentClientManager.saveProfile(fixture())
        await state.syncFromAgentClientManager()
        await state.acpCatalogTasks["fixture"]?.value
        await state.acpClientsSaveTask?.value

        let models = state.availableAgentModelSections().flatMap(\.models).filter { $0.provider == .acp }
        XCTAssertEqual(models.map(\.id), ["fixture::vendor/one", "fixture::vendor/two"])
        XCTAssertEqual(models.first?.displayName, "One")
        XCTAssertEqual(state.reasoningLevels(for: .acp, model: "fixture::vendor/one").map(\.id), ["high"])
        let saved = await persistence.loadACPClients()
        XCTAssertEqual(saved.first?.models, ["vendor/one", "vendor/two"])
        XCTAssertEqual(saved.first?.modelOptions?.first?.description, "Fast")
        XCTAssertEqual(saved.first?.thinkingLevelsByModel?["vendor/two"], [])
        await state.syncFromAgentClientManager()
        XCTAssertNil(state.acpCatalogTasks["fixture"])
    }

    func testExistingEmptyProfileRecoversAndFailedRefreshPreservesCatalog() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let persistence = MockAppStatePersistence()
        var profile = fixture()
        try makeState(in: directory, persistence: persistence).agentClientManager.saveProfile(profile)
        let state = makeState(in: directory, persistence: persistence)
        state.acpClients = [AppState.makeACPClientSpec(from: profile, preserving: nil)]
        await state.syncFromAgentClientManager()
        await state.acpCatalogTasks[profile.id]?.value
        XCTAssertEqual(state.acpClients.first?.models.count, 2)

        profile.installation.launch = .binary(path: "/missing/acp", args: [])
        try state.agentClientManager.saveProfile(profile)
        await state.syncFromAgentClientManager()
        await state.acpCatalogTasks[profile.id]?.value
        XCTAssertEqual(state.acpClients.first?.models.count, 2)

        profile.recordSignIn(method: .init(id: "login", name: "Login"), supportsLogout: true,
                             account: ClientAccount(name: "Another account"))
        try state.agentClientManager.saveProfile(profile)
        await state.syncFromAgentClientManager()
        await state.acpCatalogTasks[profile.id]?.value
        XCTAssertEqual(state.acpClients.first?.models, [])
        XCTAssertNil(state.acpThinkingLevelsByClient[profile.id])
    }

    func testInstalledOpenCodeCatalog() async throws {
        guard let binary = ProcessInfo.processInfo.environment["RXCODE_TEST_OPENCODE_BINARY"] else {
            throw XCTSkip("Set RXCODE_TEST_OPENCODE_BINARY to run against an installed OpenCode client.")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = makeState(in: directory, persistence: MockAppStatePersistence())
        let profile = ACPClientProfile(installation: ACPInstallation(
            id: "live", registryID: "opencode", name: "OpenCode",
            launch: .binary(path: binary, args: ["acp"])
        ))
        try state.agentClientManager.saveProfile(profile)
        await state.syncFromAgentClientManager()
        await state.acpCatalogTasks[profile.id]?.value
        let models = state.availableAgentModelSections().flatMap(\.models).filter { $0.id.hasPrefix("live::") }
        let clientID = state.sdkClientID(for: .acp, acpClientID: profile.id)
        XCTAssertEqual(state.agentClientManager.readiness(for: clientID).state, .ready)
        XCTAssertFalse(models.isEmpty)
        XCTAssertFalse(models.contains { $0.id == "live::" })
        XCTAssertEqual(models.count, state.acpClients.first?.models.count)
        print("OpenCode returned \(models.count) picker models.")
    }

    func testDisabledProfileSkipsDiscoveryAndDoesNotInheritAnotherProfilesModels() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = makeState(in: directory, persistence: MockAppStatePersistence())
        var profile = fixture()
        profile.enabled = false
        state.acpClients = [ACPClientSpec(id: "another", registryId: "opencode", displayName: "Other",
                                          launch: .custom(command: "/bin/false", args: [], env: [:]), models: ["private"])]
        try state.agentClientManager.saveProfile(profile)
        await state.syncFromAgentClientManager()
        XCTAssertNil(state.acpCatalogTasks[profile.id])
        XCTAssertEqual(state.acpClients.first?.models, [])
        profile.enabled = true
        try state.agentClientManager.saveProfile(profile)
        await state.syncFromAgentClientManager()
        let probe = try XCTUnwrap(state.acpCatalogTasks[profile.id])
        profile.enabled = false
        try state.agentClientManager.saveProfile(profile)
        await state.syncFromAgentClientManager()
        await probe.value
        XCTAssertTrue(probe.isCancelled)
        XCTAssertEqual(state.acpClients.first?.models, [])
    }
}
