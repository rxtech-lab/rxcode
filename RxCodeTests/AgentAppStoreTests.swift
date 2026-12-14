import XCTest
import RxCodeCore
@testable import RxCode

@MainActor
final class AgentAppStoreTests: XCTestCase {
    func testPowerTelemetryPreservesSignedWattsAndReportsStaleOrMissingData() {
        let now = Date(timeIntervalSince1970: 1000)
        let fields = AgentAppWorker.telemetry([
            "PowerTelemetryData": ["SystemPowerIn": 42593, "SystemLoad": 49278, "BatteryPower": NSNumber(value: UInt64(bitPattern: -6685))],
            "ExternalConnected": true, "AdapterDetails": ["Watts": 65], "UpdateTime": 990
        ], now: now)
        XCTAssertEqual(fields["inputWatts"] as? Double, 42.593)
        XCTAssertEqual(fields["loadWatts"] as? Double, 49.278)
        XCTAssertEqual(fields["batteryWatts"] as? Double, -6.685)
        XCTAssertEqual(fields["adapterRatedWatts"] as? Int, 65)
        XCTAssertEqual(fields["stale"] as? Bool, false)
        XCTAssertEqual(fields["batteryRecordAt"] as? String, Date(timeIntervalSince1970: 990).ISO8601Format())
        for stamp in [909, 1001] {
            let stale = AgentAppWorker.telemetry(["UpdateTime": stamp, "PowerTelemetryData":
                ["SystemPowerIn": 42593, "SystemLoad": 49278, "BatteryPower": -6685]], now: now)
            XCTAssertEqual(stale["stale"] as? Bool, true)
            for key in ["inputWatts", "loadWatts", "batteryWatts"] { XCTAssertTrue(stale[key] is NSNull) }
        }
        let unplugged = AgentAppWorker.telemetry(["ExternalConnected": false, "UpdateTime": 1000,
            "AdapterDetails": ["Watts": 65], "PowerTelemetryData": ["SystemPowerIn": 42000, "BatteryPower": -7000]], now: now)
        XCTAssertTrue(unplugged["inputWatts"] is NSNull)
        XCTAssertTrue(unplugged["adapterRatedWatts"] is NSNull)
        XCTAssertTrue(unplugged["loadWatts"] is NSNull)
        XCTAssertEqual(unplugged["batteryWatts"] as? Double, -7)
        let partial = AgentAppWorker.telemetry(["UpdateTime": 1000, "PowerTelemetryData": ["SystemLoad": 0]], now: now)
        XCTAssertEqual(partial["loadWatts"] as? Double, 0)
        XCTAssertTrue(partial["batteryWatts"] is NSNull)
        XCTAssertTrue(partial["inputWatts"] is NSNull)
        let missing = AgentAppWorker.telemetry(["AdapterDetails": ["Watts": 65]], now: now)
        XCTAssertTrue(missing["inputWatts"] is NSNull)
        XCTAssertTrue(missing["telemetryAt"] is NSNull)
        XCTAssertEqual(missing["stale"] as? Bool, true)
    }

    func testMissingConnectionWithFreshAdapterDataFailsClosed() {
        let fields = AgentAppWorker.telemetry([
            "UpdateTime": 1000, "AdapterDetails": ["Watts": 65],
            "PowerTelemetryData": ["SystemPowerIn": 42000, "SystemLoad": 46000, "BatteryPower": -4000]
        ], now: Date(timeIntervalSince1970: 1001))
        XCTAssertEqual(fields["stale"] as? Bool, false)
        XCTAssertTrue(fields["inputWatts"] is NSNull)
        XCTAssertTrue(fields["adapterRatedWatts"] is NSNull)
        XCTAssertEqual(fields["loadWatts"] as? Double, 46)
        XCTAssertEqual(fields["batteryWatts"] as? Double, -4)
        XCTAssertEqual(fields["telemetryAt"] as? String, fields["batteryRecordAt"] as? String)
    }

    func testLocalApprovalRefreshFreezeAndDeletion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = AgentAppStore()
        await store.load(from: root) {}
        let code = try AgentAppCode(json: [
            "id": .string(UUID().uuidString), "language": "javascript",
            "source": "return {count: (input.state.count || 0) + 1};"
        ])
        let spec = JSONUISpec(root: "note", elements: ["note": .init(type: "TextField", props: ["label": "Note"])])
        try await store.install(owner: "test", title: "Counter", spec: spec, code: code)
        let pending = try XCTUnwrap(store.apps.first)
        do {
            try await store.perform(.init(pending, .approve), local: false)
            XCTFail("Unreviewed remote approval must fail")
        } catch AgentAppError.invalid {}
        XCTAssertTrue(store.inventory(owner: "other").isEmpty)
        XCTAssertEqual(store.inventory(owner: "test").first?["id"]?.stringValue, code.id.uuidString)
        let other = try AgentAppCode(json: [
            "id": .string(UUID().uuidString), "language": "javascript", "source": "return {};"
        ])
        do {
            try await store.install(owner: "test", title: " counter ", spec: spec, code: other)
            XCTFail("Equivalent app titles should direct the agent to the existing app")
        } catch IDEToolError.invalidArguments(let message) {
            XCTAssertTrue(message.contains(pending.id.uuidString))
        }
        var approval = AgentAppCommand(pending, .approve)
        approval.reviewedCode = other
        do {
            try await store.perform(approval, local: false)
            XCTFail("Approval must match the reviewed app")
        } catch AgentAppError.invalid {}
        approval.reviewedCode = try store.review(.init(pending, .review))
        try await store.perform(approval, local: false)
        let first = try XCTUnwrap(store.apps.first)
        XCTAssertEqual(first.state["count"], .number(1), first.failure ?? "")
        try await store.perform(.init(first, .invoke("refresh", [:])))
        let second = try XCTUnwrap(store.apps.first)
        XCTAssertEqual(second.state["count"], .number(2))
        var stop = AgentAppCommand(second, .stop)
        stop.frozenInputs = ["note": "Draft"]
        try await store.perform(stop)
        await store.load(from: root) {}
        let frozen = try XCTUnwrap(store.apps.first)
        XCTAssertEqual(frozen.status, .stopped)
        XCTAssertEqual(frozen.inputs["note"], "Draft")
        XCTAssertEqual(frozen.state, second.state)
        do {
            try await store.perform(.init(second, .invoke("refresh", [:])))
            XCTFail("Stale actions must not restart a stopped app")
        } catch AgentAppError.stale {}
        try await store.perform(.init(frozen, .delete))
        await store.load(from: root) {}
        XCTAssertTrue(store.apps.isEmpty)
        do {
            try await store.install(owner: "test", title: "Counter", spec: spec, code: code)
            XCTFail("An old card must not reinstall deleted code")
        } catch AgentAppError.stale {}
    }
}
