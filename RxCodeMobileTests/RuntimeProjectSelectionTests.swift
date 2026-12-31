import RuntimeProtocol
@testable import RxCodeChatKit
import RxCodeCore
@testable import RxCodeMobile
import RxCodeSync
import SwiftUI
import ViewInspector
import XCTest

extension MobileRuntimeWorkspaceTests {
    func testAddProjectSurvivesPageAndSizeClassChanges() async throws {
        let session = try makeSession()
        await session.refresh()
        let state = MobileAppState(runtimeSession: session)
        state.applyRuntimeProjects(session)
        try await state.loadTaskBoard(projectID: folder.id)
        let thread = try XCTUnwrap(session.conversationSummaries.first)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        let host = UIHostingController(rootView: RemoteWorkspaceView(addingRuntimeProject: true)
            .environmentObject(state)
            .environment(MobileCloudState())
            .environment(\.scenePhase, .active)
            .environment(\.runtimeFlowcyProjects, ProjectFixture()))
        window.rootViewController = host
        window.makeKeyAndVisible()
        try await Task.sleep(for: .seconds(1))
        let sheet = try XCTUnwrap(host.presentedViewController)
        func find<T: UIView>(_ type: T.Type, in parent: UIView) -> T? {
            if let view = parent as? T { return view }
            for child in parent.subviews {
                if let view = find(type, in: child) { return view }
            }
            return nil
        }
        func capture(_ name: String) {
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        let source = try XCTUnwrap(find(UISegmentedControl.self, in: sheet.view))
        XCTAssertEqual(source.numberOfSegments, 3)
        XCTAssertEqual(source.selectedSegmentIndex, 0)
        capture("Flowcy projects")
        let list = try XCTUnwrap(find(UICollectionView.self, in: sheet.view))
        XCTAssertTrue((0..<list.numberOfSections).contains { list.numberOfItems(inSection: $0) == 3 })
        source.selectedSegmentIndex = 1
        source.sendActions(for: .valueChanged)
        try await Task.sleep(for: .milliseconds(400))
        let field = try XCTUnwrap(find(UITextField.self, in: sheet.view))
        XCTAssertEqual(field.placeholder, "HTTPS or SSH URL")
        field.text = "git@git.example:team/demo.git"
        field.sendActions(for: .editingChanged)
        let form = try XCTUnwrap(find(UICollectionView.self, in: sheet.view))
        let name = try XCTUnwrap(form.visibleCells.compactMap { find(UITextField.self, in: $0) }
            .first { $0.placeholder == "Folder name" })
        name.text = "demo"
        name.sendActions(for: .editingChanged)
        state.pendingDeepLink = MobileDeepLink(sessionID: thread.id.uuidString, projectID: folder.id)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(state.pendingDeepLink)
        if UIDevice.current.userInterfaceIdiom == .pad {
            host.traitOverrides.horizontalSizeClass = .compact
            try await Task.sleep(for: .milliseconds(500))
            host.traitOverrides.horizontalSizeClass = .regular
            try await Task.sleep(for: .milliseconds(500))
        }
        XCTAssertTrue(host.presentedViewController === sheet)
        XCTAssertEqual(find(UISegmentedControl.self, in: sheet.view)?.selectedSegmentIndex, 1)
        XCTAssertEqual(find(UITextField.self, in: sheet.view)?.text, "git@git.example:team/demo.git")
        capture("Clone after navigation")
    }
}

@MainActor
private final class ProjectFixture: RuntimeFlowcyProjects {
    let projects = [
        CloudProject(id: "one", name: "Design Studio", repositoryFullName: "studio/design-ios"),
        CloudProject(id: "two", name: "Atlas API", repositoryFullName: "atlas/server"),
        CloudProject(id: "three", name: "Release Tools", repositoryFullName: "studio/release-tools"),
        CloudProject(id: "four", name: "Unlinked")
    ]
    func refreshProjects() async throws {}
}

extension RuntimeVisualTests {
    func testSelectFlowcyRepository() async throws {
        let cloud = ProjectFixture()
        let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")
        let repo = try XCTUnwrap(RuntimeRepository(cloud.projects[0]))
        var draft = RuntimeProjectDraft(source: .flowcy)
        let picker = RuntimeAddProject(draft: Binding(get: { draft }, set: { draft = $0 }),
                                       project: nil, machineName: machine.name)
        try picker.repositoryButton(repo).inspect().button().tap()
        XCTAssertEqual(draft.flowcyFolder, "design-ios")
        let id = UUID()
        guard case .clone(id, "https://github.com/studio/design-ios.git", "design-ios", nil, nil, "one") =
                draft.command(id: id) else { return XCTFail("Unexpected Flowcy clone request") }

        draft.github.method = .flowcyApp
        let link = RuntimeLink(machine: machine, project: nil, githubEnabled: true, draft: draft)
        try await capture("Add Flowcy project", delay: .seconds(1), view:
            Color.clear.sheet(isPresented: .constant(true)) { link }
                .environment(\.runtimeFlowcyProjects, cloud),
            verify: { window in
                XCTAssertNotNil(window.rootViewController?.presentedViewController)
            })
        var workspace = RuntimeWorkspace(id: id, path: "/workspaces/design-ios", branch: "main", revision: nil, dirty: false)
        workspace.githubRepository = repo.slug
        workspace.githubMethod = .personalToken
        let access = RuntimeGitHubAccessSheet(workspace: workspace, machine: machine.name) { _ in RuntimeReply() }
        try await capture("Project GitHub access", delay: .seconds(1), view:
            Color.clear.sheet(isPresented: .constant(true)) { access })
    }
}
