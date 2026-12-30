import AgentManagementUI
import Foundation
import RxAgentClients
import RxCodeCore
import XCTest
@testable import RxCode

@MainActor
final class ACPModelDiscoveryTests: XCTestCase {
    func testDiscoveryCoalescesIndependentProvidersAndExpiresAfterOneHour() async {
        var time = Date(timeIntervalSince1970: 1_000)
        let cache = LocalModelDiscovery(now: { time })
        var requests: [LocalModelDiscovery.Client] = []
        func load(_ client: LocalModelDiscovery.Client, force: Bool = false) -> Task<Void, Never>? {
            cache.refresh(client, force: force) {
                requests.append(client)
            } publish: { _ in true }
        }

        for client in [LocalModelDiscovery.Client.claude, .codex, .acp("a"), .acp("b")] {
            let pending = load(client)
            XCTAssertNotNil(pending)
            XCTAssertEqual(load(client), pending)
            await pending?.value
            XCTAssertNil(load(client))
        }
        XCTAssertEqual(requests, [.claude, .codex, .acp("a"), .acp("b")])
        time.addTimeInterval(3_599)
        XCTAssertNil(load(.claude))
        await load(.acp("a"), force: true)?.value
        time.addTimeInterval(1)
        await load(.claude)?.value
        XCTAssertNil(load(.acp("a")))
        XCTAssertEqual(requests, [.claude, .codex, .acp("a"), .acp("b"), .acp("a"), .claude])
    }

    func testFailureBacksOffAndInvalidationRejectsStaleResults() async throws {
        var time = Date(timeIntervalSince1970: 1_000)
        let cache = LocalModelDiscovery(now: { time })
        var results: [String] = []
        func load(_ name: String) -> Task<Void, Never>? {
            cache.refresh(.codex) { name } publish: { result in
                results.append(result)
                return result != "failed"
            }
        }
        await load("failed")?.value
        time.addTimeInterval(59)
        XCTAssertNil(load("too soon"))
        time.addTimeInterval(1)
        let stale = try XCTUnwrap(load("old account"))
        cache.invalidate(.codex)
        await load("new account")?.value
        await stale.value
        XCTAssertTrue(stale.isCancelled)
        XCTAssertEqual(results, ["failed", "new account"])
        XCTAssertNil(load("duplicate"))
    }

    func testSessionUpdatesSupersedeProbesAndReachMobileWithoutDuplicatingDiscovery() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = makeState(in: directory, persistence: MockAppStatePersistence())
        let client = AppState.makeACPClientSpec(from: fixture(), preserving: nil)
        state.acpClients = [client]
        let oldProbe = try XCTUnwrap(state.startACPCatalog(client))
        state.applyDiscoveredACPModels(clientId: client.id, config: .init(configId: "model",
            options: [.init(value: "vendor/live", name: "Live")]))
        await oldProbe.value
        XCTAssertTrue(oldProbe.isCancelled)
        XCTAssertNil(state.startACPCatalog(client))
        let sections = state.availableAgentModelSections(includeFlowcy: true)
        let mobile = state.mobileSettingsSnapshot()
        XCTAssertEqual(mobile.modelSections, sections)
        XCTAssertEqual(mobile.availableModels, sections.flatMap(\.models))
        XCTAssertEqual(sections.filter { $0.provider == .acp }.flatMap(\.models).map(\.id), ["fixture::vendor/live"])
        state.invalidateACPCatalog(client.id, clearModels: true)
        XCTAssertEqual(state.acpClients.first?.models, [])
        XCTAssertNil(state.acpClients.first?.modelOptions)
        XCTAssertEqual(state.mobileSettingsSnapshot().modelSections?.first { $0.provider == .acp }?.models.first?.id,
                       "fixture::")
    }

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
        await state.localModelDiscovery.running[.acp("fixture")]?.value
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
        XCTAssertNil(state.localModelDiscovery.running[.acp("fixture")])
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
        await state.localModelDiscovery.running[.acp(profile.id)]?.value
        XCTAssertEqual(state.acpClients.first?.models.count, 2)

        profile.installation.launch = .binary(path: "/missing/acp", args: [])
        try state.agentClientManager.saveProfile(profile)
        await state.syncFromAgentClientManager()
        await state.localModelDiscovery.running[.acp(profile.id)]?.value
        XCTAssertEqual(state.acpClients.first?.models.count, 2)

        profile.recordSignIn(method: .init(id: "login", name: "Login"), supportsLogout: true,
                             account: ClientAccount(name: "Another account"))
        try state.agentClientManager.saveProfile(profile)
        await state.syncFromAgentClientManager()
        await state.localModelDiscovery.running[.acp(profile.id)]?.value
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
        await state.localModelDiscovery.running[.acp(profile.id)]?.value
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
        XCTAssertNil(state.localModelDiscovery.running[.acp(profile.id)])
        XCTAssertEqual(state.acpClients.first?.models, [])
        profile.enabled = true
        try state.agentClientManager.saveProfile(profile)
        await state.syncFromAgentClientManager()
        let probe = try XCTUnwrap(state.localModelDiscovery.running[.acp(profile.id)])
        profile.enabled = false
        try state.agentClientManager.saveProfile(profile)
        await state.syncFromAgentClientManager()
        await probe.value
        XCTAssertTrue(probe.isCancelled)
        XCTAssertEqual(state.acpClients.first?.models, [])
    }
}
