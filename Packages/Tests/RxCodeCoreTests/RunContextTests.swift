import Foundation
import Testing
@testable import RxCodeCore

struct RunContextTests {
    @Test func checkoutIdentityAndRenames() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let linked = root.appendingPathComponent("Shop Cart")
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: linked)
        var project = Project(name: "Shop", path: root.path)
        let profile = UUID()
        let main = RunContext(project: project, profileID: profile)
        let cart = RunContext(project: project, profileID: profile, checkout: linked.path)
        #expect(main.key.checkoutLabel == "main")
        #expect(cart.key.checkoutLabel == "Shop Cart")
        #expect(main.key != cart.key)
        #expect(cart.key == cart.relaunched().key)
        #expect(cart.executionID != cart.relaunched().executionID)
        project.name = "Renamed"
        #expect(main.key == RunInstanceKey(project: project, profileID: profile, checkout: root.path))
        #expect(cart.key == RunInstanceKey(project: project, profileID: profile, checkout: alias.path))
        #expect(cart.key != RunInstanceKey(project: project, profileID: UUID(), checkout: linked.path))
    }

    @Test func hostnameSafetyAndCollisions() throws {
        let project = Project(name: "Shop", path: "/shop")
        let key = RunInstanceKey(project: project, profileID: UUID(), checkout: "/trees/Cart")
        let route = RunRouteKey(instance: key)
        let name = route.hostname(project: "Shop!", profile: "Web", excluding: [])
        #expect(name.wholeMatch(of: /shop-cart-web-[0-9a-f]{8}\.localhost/) != nil)
        let extended = route.hostname(project: "Shop!", profile: "Web", excluding: [name])
        #expect(extended.hasPrefix(String(name.dropLast(".localhost".count))))
        #expect(extended.count == name.count + 1)
        let long = route.hostname(project: String(repeating: "A /", count: 500), profile: "🔥", excluding: [])
        #expect(long.utf8.count <= 63 + ".localhost".count)
        #expect(long.wholeMatch(of: /[a-z0-9-]+\.localhost/) != nil)
        let unicode = route.hostname(project: "猫 🐈", profile: "🐈", excluding: [])
        #expect(unicode.hasPrefix("run-cart-run-"))
        for different in [RunRouteKey(instance: key, checkoutGeneration: 1), RunRouteKey(instance: key, serviceID: "api")] {
            #expect(different.hostname(project: "Shop!", profile: "Web", excluding: []) != name)
        }
    }
}
