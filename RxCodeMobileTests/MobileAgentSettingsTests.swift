import RxCodeCore
import SwiftUI
import XCTest
@testable import RxCodeMobile

@MainActor
final class MobileAgentSettingsTests: XCTestCase {
    func testSubagentModelInProfile() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let profile = AgentProfile(name: "Workspace Planner", agent: .init(provider: .claudeCode, model: "Opus"))
        let state = MobileAppState()
        state.isPaired = true
        state.pairedDesktopName = "Mac Studio"
        let editor = MobileAgentEditorSheet(draft: .init(profile: profile, isNew: true)) { _ in }
            .environmentObject(state)
            .environment(FlowcyAgentState())
        window.rootViewController = UIHostingController(rootView: editor)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(500))
        func form(in view: UIView) -> UICollectionView? {
            if let collection = view as? UICollectionView { return collection }
            for child in view.subviews {
                if let collection = form(in: child) { return collection }
            }
            return nil
        }
        let list = try XCTUnwrap(form(in: window))
        let models = 3 // Runtime, identity, and appearance precede the models.
        XCTAssertGreaterThan(list.numberOfSections, models)
        guard list.numberOfSections > models else { return }
        XCTAssertGreaterThanOrEqual(list.numberOfItems(inSection: models), 3)
        list.scrollToItem(at: IndexPath(item: 0, section: models), at: .top, animated: false)
        list.contentOffset.y -= 46
        try await Task.sleep(for: .milliseconds(300))
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "iPhone Agent Models"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
