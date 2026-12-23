import RxCodeCore
import RxCodeSync
import UIKit
import XCTest

final class MobileBriefingFilterUITests: XCTestCase {
    @MainActor
    func testProjectListStaysScrolledDuringMacUpdates() async throws {
        let session = try UITestRunner.launch(.any, on: self)
        let app = session.app
        let robot = session.robot
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        if isPad {
            robot.tap(robot.sidebarBriefingItem, "Briefing sidebar item")
        }

        var projects = (1...32).map { Project(id: UUID(), name: "Project \($0)", path: "/projects/\($0)") }
        let now = Date()
        func publishProjects() {
            let briefings = projects.map {
                MobileBranchBriefing(projectId: $0.id, branch: "main", briefing: "Status for \($0.name)", updatedAt: now)
            }
            session.server.updateWorkspace(MockFixtures(
                projects: projects, sessions: [], branchBriefings: briefings, briefingPlans: [],
                briefingDocuments: [], threadSummaries: [], messagesBySession: [:]
            ))
        }
        func card(_ project: Project) -> XCUIElement {
            let prefix = isPad ? "briefing-list-card-" : "briefing-card-"
            return app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix + project.id.uuidString)).firstMatch
        }
        publishProjects()
        robot.assertExists(card(projects[0]), "updated timeline")
        let filter = app.buttons["briefing-filter-menu"]
        robot.tap(filter, "Briefing filters")
        let list = app.collectionViews["briefing-filter-list"]
        robot.assertExists(list, "filter list")
        let last = list.buttons["Project 32"]
        for _ in 0..<8 {
            if last.exists && last.isHittable { break }
            list.swipeUp()
        }
        XCTAssertTrue(last.isHittable)
        let y = last.frame.midY

        projects.reverse()
        projects[0].name = "Renamed Project"
        publishProjects()
        try await assertPosition(of: last, remainsAt: y)
        last.tap()
        robot.tap(app.buttons["Done"], "apply project selection")
        robot.assertExists(card(projects[0]), "selected project after sync")
        XCTAssertFalse(card(projects[1]).exists)

        robot.tap(filter, "reopen Briefing filters")
        robot.assertExists(list.buttons["Renamed Project"], "refreshed project options")
        capture("Briefing filters after sync")
        robot.tap(app.buttons["Reset Filters"], "reset filters")
        robot.tap(app.buttons["Done"], "close filters")
        robot.assertExists(card(projects[1]), "unfiltered timeline")
    }

    @MainActor
    func testBranchMenuStaysScrolledDuringSessionUpdates() async throws {
        let session = try UITestRunner.launch(.phone, on: self)
        let robot = session.robot
        let fixtures = MockFixtures.standard()
        let branches = (1...36).map { "feature-\($0)" }
        session.server.updateWorkspace(fixtures, branches: fixtures.projects.map {
            ProjectBranchInfo(projectId: $0.id, currentBranch: "main", availableBranches: branches)
        })
        robot.tap(robot.anyBriefingCard, "project briefing")
        robot.tap(robot.briefingDetailNewThreadButton, "new thread")
        let app = session.app
        let tutorial = app.buttons["Continue"].firstMatch
        if tutorial.waitForExistence(timeout: 2), tutorial.isHittable { tutorial.tap() }
        let picker = app.buttons["new-thread-branch-picker"]
        if !picker.isHittable {
            app.staticTexts["Describe a task, paste a snippet, or ask a question."].swipeUp()
        }
        robot.tap(picker, "branch menu")
        let list = app.scrollViews["mobile-action-list"].firstMatch
        robot.assertExists(list, "branch list")
        let last = list.buttons["feature-36"]
        // XCTest can report an empty swipe target for a popover scroll view.
        // Drive the gesture from the app, keeping both points inside the menu.
        let origin = app.coordinate(withNormalizedOffset: .zero)
        for _ in 0..<12 {
            if last.exists && last.isHittable { break }
            let bounds = list.frame.intersection(app.frame)
            guard !bounds.isEmpty else {
                try await Task.sleep(for: .milliseconds(200))
                continue
            }
            let x = bounds.midX - app.frame.minX
            let y = bounds.minY - app.frame.minY
            let start = origin.withOffset(CGVector(dx: x, dy: y + bounds.height * 0.8))
            let end = origin.withOffset(CGVector(dx: x, dy: y + bounds.height * 0.2))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        guard last.exists && last.isHittable else {
            return XCTFail("Could not scroll to feature-36 in the branch menu")
        }
        let y = last.frame.midY
        session.server.sendComputerUseStatus(UUID(), in: "sess-alpha-1")
        session.server.sendComputerUseStatus(UUID(), in: "sess-beta-1")
        session.server.sendComputerUseStatus(nil, in: "sess-alpha-1")
        try await assertPosition(of: last, remainsAt: y)
        capture("Branch menu after sync")
        last.tap()
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "feature-36"), object: picker)
        await fulfillment(of: [selected], timeout: 5)
    }

    @MainActor
    private func assertPosition(of row: XCUIElement, remainsAt y: CGFloat) async throws {
        // Sample the row while the relay delivers its updates. Avoid interrupting
        // an accessibility query when an inverted predicate times out.
        for _ in 0..<4 {
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertTrue(row.exists)
            XCTAssertEqual(row.frame.midY, y, accuracy: 2)
        }
        XCTAssertTrue(row.isHittable)
    }

    @MainActor
    private func capture(_ name: String) {
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
