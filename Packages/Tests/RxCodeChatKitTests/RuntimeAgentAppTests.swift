import Foundation
import RxCodeCore
import Testing
@testable import RxCodeChatKit

struct RuntimeAgentAppTests {
    private func definition(_ id: UUID = UUID()) -> [String: JSONValue] {
        [
            "title": "Clock", "presentation": "mini_app", "app": ["id": .string(id.uuidString)],
            "spec": ["root": "r", "elements": ["r": ["type": "Text", "props": ["text": "Clock"]]]]
        ]
    }

    @Test func catalogDistinguishesNativeViewsAndPendingCode() throws {
        #expect(try RuntimeAgentApp.catalog(nil).isEmpty)
        let native = definition()
        var live = definition()
        let appID = UUID()
        live["app"] = [
            "id": .string(appID.uuidString), "language": "javascript",
            "source": "return {time: Date.now()};", "interval": 60
        ]
        let apps = try RuntimeAgentApp.catalog(JSONEncoder().encode([native, live]))
        #expect(apps.count == 2)
        #expect(apps.first?.code == nil)
        #expect(apps.first?.spec.root == "r")
        #expect(apps.last?.id == appID)
        #expect(apps.last?.code?.language == .javascript)
        #expect(apps.last?.code?.interval == 60)
        #expect(apps.last?.definition == live)
    }

    @Test func catalogRejectsDuplicateIDsInvalidViewsAndOversizedDefinitions() throws {
        let native = definition()
        let invalid: [[String: JSONValue]] = [
            ["presentation": "inline"], ["app": ["id": "invalid"]], ["title": .string(String(repeating: "x", count: 121))],
            ["spec": ["root": "missing", "elements": [:]]], ["details": .string(String(repeating: "x", count: 65_536))],
            ["app": ["id": .string(UUID().uuidString), "language": "swift", "source": "return [:]", "interval": 1]]
        ]
        var catalogs = [[native, native], (0..<33).map { _ in definition() }]
        catalogs += invalid.map { [native.merging($0) { _, value in value }] }
        for catalog in catalogs {
            let data = try JSONEncoder().encode(catalog)
            #expect(throws: (any Error).self) { try RuntimeAgentApp.catalog(data) }
        }
    }
}
