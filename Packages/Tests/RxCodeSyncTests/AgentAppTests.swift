import Foundation
import Testing
import RxCodeCore
import RxCodeSync

struct AgentAppTests {
    @Test func runtimeProposalRoundTripsWithoutAnApprovalCommand() throws {
        let owner = "runtime:build:\(UUID().uuidString)"
        let definition: [String: JSONValue] = [
            "title": "Clock", "presentation": "mini_app",
            "app": ["id": .string(UUID().uuidString), "language": "javascript", "source": "return {};"],
            "spec": ["root": "r", "elements": ["r": ["type": "Text", "props": ["text": "Clock"]]]]
        ]
        var request = AgentRequestPayload(operation: .manageApp)
        request.runtimeApp = .init(owner: owner, definition: definition)
        let data = try JSONEncoder().encode(request)
        let decoded = try JSONDecoder().decode(AgentRequestPayload.self, from: data)
        #expect(decoded.operation == .manageApp)
        #expect(decoded.runtimeApp?.owner == owner)
        #expect(decoded.runtimeApp?.definition == definition)
        #expect(decoded.appCommand == nil)
    }

    @Test func snapshotDoesNotIncludeSourceAndCommandPreservesRevision() throws {
        let code = try AgentAppCode(json: .object([
            "id": .string(UUID().uuidString), "language": .string("javascript"),
            "source": .string("return input.power;"), "interval": .number(60)
        ]))
        let spec = JSONUISpec(root: "stack", elements: [
            "stack": .init(type: "Stack", children: ["reading", "update"]),
            "reading": .init(type: "Stat", props: ["label": .string("Battery"), "value": .object(["bind": .string("battery")])]),
            "update": .init(type: "Button", props: ["label": .string("Refresh"), "action": .object([
                "type": .string("invoke"), "name": .string("sample")
            ])])
        ])
        var app = try AgentApp(owner: "cloud:test", title: "Power", host: "Mac", spec: spec, code: code)
        app.state["battery"] = .number(72)
        #expect(app.rendered.elements["reading"]?.props["value"] == .number(72))
        #expect(app.accepts("sample"))
        #expect(!app.accepts("unknown"))
        var hub = AgentHubSnapshot()
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        #expect(try decoder.decode(AgentHubSnapshot.self, from: encoder.encode(hub)).apps == nil)
        hub.apps = [app]
        let bytes = try encoder.encode(hub)
        #expect(!String(decoding: bytes, as: UTF8.self).contains(code.source))
        #expect(try decoder.decode(AgentHubSnapshot.self, from: bytes).apps == [app])
        var request = AgentRequestPayload(operation: .manageApp)
        request.appCommand = .init(app, .stop)
        let decoded = try decoder.decode(AgentRequestPayload.self, from: encoder.encode(request))
        #expect(decoded.appCommand?.revision == app.revision)
        #expect(decoded.appCommand?.owner == app.owner)
        #expect(decoded.runtimeApp == nil)
        var response = AgentResultPayload(clientRequestID: request.clientRequestID, ok: true)
        response.appReviewCode = code
        #expect(try decoder.decode(AgentResultPayload.self, from: encoder.encode(response)).appReviewCode == code)
        request.appCommand = .init(app, .approve)
        request.appCommand?.reviewedCode = code
        #expect(try decoder.decode(AgentRequestPayload.self, from: encoder.encode(request)).appCommand?.reviewedCode == code)
    }

    @Test func legacyPowerCardUsesRecordTimeAndHostRefresh() throws {
        let code = try AgentAppCode(json: [
            "id": .string(UUID().uuidString), "language": "javascript", "source": "return input.power;", "power": true
        ])
        let spec = JSONUISpec(root: "root", elements: [
            "root": .init(type: "Stack", children: ["message", "time", "input", "load", "refresh"]),
            "message": .init(type: "Text", props: ["text": "Old caption"]),
            "time": .init(type: "Stat", props: ["label": "Telemetry time", "value": ["bind": "telemetryAt"]]),
            "input": .init(type: "Stat", props: ["label": "Input", "value": ["bind": "inputWatts"]]),
            "load": .init(type: "Stat", props: ["label": "Load", "value": ["bind": "loadWatts"]]),
            "refresh": .init(type: "Button", props: ["label": "Refresh", "action": ["type": "invoke", "name": "refresh"]])
        ])
        var app = try AgentApp(owner: "test", title: "Power", host: "Mac", spec: spec, code: code)
        app.state = ["stale": true, "inputWatts": .number(45), "loadWatts": .null, "telemetryAt": "record"]
        let view = app.rendered
        #expect(view.issues.isEmpty)
        #expect(view.elements["refresh"] == nil)
        #expect(view.elements["time"]?.props["label"] == "Battery record time")
        #expect(view.elements["time"]?.props["value"] == "record")
        #expect(view.elements["message"]?.props["text"]?.stringValue?.contains("Individual power field times are unknown") == true)
        #expect(view.elements["input"]?.props["value"] == "Unavailable")
        #expect(view.elements["load"]?.props["value"] == "Unavailable")
        #expect(app.spec == spec)
    }

    @Test func rejectsUnsafeIntervals() {
        for seconds in [-1, 0, 14, 86401] {
            #expect(throws: AgentAppError.self) {
                try AgentAppCode(json: .object([
                    "id": .string(UUID().uuidString), "language": .string("swift"),
                    "source": .string("return [:]"), "interval": .number(Double(seconds))
                ]))
            }
        }
    }
}
