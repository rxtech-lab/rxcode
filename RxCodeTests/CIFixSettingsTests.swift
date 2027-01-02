import RxCodeCore
import SwiftUI
import XCTest
@testable import RxCode

@MainActor
final class CIFixSettingsTests: XCTestCase {
    private func status(_ branch: String?, pr: PRState? = nil, state: CIOverallState = .failure,
                        sha: String = "abc") -> ProjectCIStatus {
        ProjectCIStatus(owner: "org", repo: "app", branch: branch, found: true, overallState: state,
                        lastUpdated: nil, headSha: sha, prNumber: pr == nil ? nil : 42, prState: pr?.rawValue,
                        prUrl: nil, workflows: [], failing: [.init(workflowName: "Build", htmlUrl: nil)])
    }

    func testScopesAndAutomation() {
        var settings = CIFixSettings()
        XCTAssertNil(settings.action(for: status("main")))
        settings.enabled = true
        XCTAssertEqual(settings.action(for: status("feature")), .automatic)
        XCTAssertNil(settings.action(for: status(nil)))
        XCTAssertNil(settings.action(for: status("main", state: .success)))

        settings.automation = .confirm
        settings.set(.main, selected: true)
        XCTAssertEqual(settings.action(for: status("main")), .confirm)
        XCTAssertNil(settings.action(for: status("feature", pr: .open)))
        settings.set(.openPR, selected: true)
        XCTAssertEqual(settings.action(for: status("main")), .confirm)
        XCTAssertEqual(settings.action(for: status("feature", pr: .open)), .confirm)
        XCTAssertNil(settings.action(for: status("feature")))
        XCTAssertNil(settings.action(for: status("feature", pr: .closed)))
        XCTAssertNil(settings.action(for: status("feature", pr: .merged)))

        settings.set(.main, selected: false)
        XCTAssertNil(settings.action(for: status("main")))
        XCTAssertEqual(settings.action(for: status("feature", pr: .open)), .confirm)
        settings.set(.openPR, selected: false)
        XCTAssertNil(settings.action(for: status("feature", pr: .open)))
        settings.set(.main, selected: true)
        settings.set(.anyBranch, selected: true)
        XCTAssertEqual(settings.scopes, .anyBranch)
        XCTAssertEqual(settings.action(for: status("feature")), .confirm)
    }

    func testExistingOptInAndWorkspacePersistence() {
        let defaults = WorkspaceDefaults(workspaceID: UUID().uuidString)
        defer { clear(defaults) }
        XCTAssertFalse(CIFixSettings(defaults: defaults).enabled)
        defaults.set(true, for: "enableAutoCIFix")
        var settings = CIFixSettings(defaults: defaults)
        XCTAssertEqual(settings.action(for: status("feature")), .automatic)
        settings.automation = .confirm
        settings.scopes = [.main, .openPR]
        settings.save(to: defaults)
        XCTAssertEqual(CIFixSettings(defaults: defaults), settings)
        XCTAssertFalse(CIFixSettings(defaults: WorkspaceDefaults(workspaceID: UUID().uuidString)).enabled)
    }

    private func clear(_ defaults: WorkspaceDefaults) {
        for key in ["enableAutoCIFix", "ciFixAutomation", "ciFixScopes"] {
            UserDefaults.standard.removeObject(forKey: defaults.key(key))
        }
    }

    func testConfirmationQueueSkipsAndDiscardsStaleRequests() throws {
        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        app.workspaceDefaults = WorkspaceDefaults(workspaceID: UUID().uuidString)
        defer { clear(app.workspaceDefaults) }
        app.ciFixSettings.automation = .confirm
        app.ciFixSettings.enabled = true
        let first = CIFixConfirmation(projectID: UUID(), projectName: "One", branch: "main",
                                      signature: "sha:abc", workflows: ["Build"])
        let second = CIFixConfirmation(projectID: UUID(), projectName: "Two", branch: "feature",
                                       signature: "sha:abc", workflows: ["Tests"])
        app.ciStatusByProject = [first.projectID: status("main"), second.projectID: status("feature")]
        app.ciFixConfirmations = [first, second]
        app.resolveCIFix(first, approved: false)
        app.resolveCIFix(first, approved: true)
        XCTAssertEqual(app.ciFixConfirmations.map(\.id), [second.id])
        app.ciStatusByProject[second.projectID] = status("feature", sha: "def")
        XCTAssertTrue(app.ciFixConfirmations.isEmpty)
        app.ciFixConfirmations = [first]
        app.ciStatusByProject[first.projectID] = status("main", state: .success)
        XCTAssertTrue(app.ciFixConfirmations.isEmpty)
        app.ciStatusByProject[first.projectID] = status("main")
        app.ciFixConfirmations = [first]
        app.ciFixSettings.enabled = false
        XCTAssertTrue(app.ciFixConfirmations.isEmpty)
    }

    func testSettingsLayout() throws {
        var settings = CIFixSettings()
        settings.enabled = true
        settings.automation = .confirm
        settings.scopes = [.main, .openPR]
        let view = CIFixSettingsSection(settings: .constant(settings))
            .padding(24)
            .frame(width: 610, alignment: .leading)
            .background(ClaudeTheme.background)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.fittingSize.width, 610)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = "CI-settings"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
