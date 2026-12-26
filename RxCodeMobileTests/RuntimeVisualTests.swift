import RuntimeProtocol
@testable import RxCodeChatKit
import SwiftUI
import XCTest

@MainActor
final class RuntimeVisualTests: XCTestCase {
    func testMachines() async throws {
        try await capture("Execution machines", view: Form { Section { ExecutionMachines() } }
            .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline))
    }

    func testPairing() async throws {
        try await capture("Linux pairing", view: RuntimePairing {})
    }

    func testAgent() async throws {
        let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Home Server")
        try await capture("Personal agent", view: RuntimeChat(
            machine: machine, agent: .init(id: UUID(), name: "Reviewer", instructions: "Review changes.",
                                         provider: .codex, model: nil),
            workspace: nil, initial: nil))
    }

    private func capture(_ name: String, view: some View) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: NavigationStack { view })
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(500))
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
