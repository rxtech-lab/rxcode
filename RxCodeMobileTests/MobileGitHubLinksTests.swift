import RxCodeCore
import RxCodeSync
import XCTest
@testable import RxCodeMobile

@MainActor
final class MobileGitHubLinksTests: XCTestCase {
    private func status(number: Int? = 21, url: String? = nil) -> ProjectCIStatus {
        ProjectCIStatus(owner: "Example", repo: "Alpha", branch: "feature", found: true, overallState: .success,
                        lastUpdated: nil, headSha: nil, prNumber: number, prState: "open", prUrl: url,
                        workflows: [], failing: [])
    }

    func testProjectDestinations() {
        let links = MobileGitHubLinks(repository: "example/alpha", status: status(), branch: "feature")
        XCTAssertEqual(links?.repository.absoluteString, "https://github.com/example/alpha")
        XCTAssertEqual(links?.pullRequests.absoluteString, "https://github.com/example/alpha/pull/21")
        let fromURL = status(number: nil, url: "https://github.com/Example/Alpha/pull/7")
        XCTAssertEqual(MobileGitHubLinks(repository: "example/alpha", status: fromURL)?.number, 7)
        XCTAssertNil(MobileGitHubLinks(repository: nil, status: status()))
        XCTAssertNil(MobileGitHubLinks(repository: "example/../other", status: nil))
    }

    func testStaleOrUntrustedStatusFallsBackToList() {
        let other = status(number: nil, url: "https://github.com/other/alpha/pull/3")
        let external = status(number: nil, url: "https://example.org/example/alpha/pull/3")
        for value in [nil, other, external, status(number: -1)] {
            XCTAssertEqual(MobileGitHubLinks(repository: "example/alpha", status: value)?.pullRequests.absoluteString,
                           "https://github.com/example/alpha/pulls")
        }
        XCTAssertNil(MobileGitHubLinks(repository: "example/beta", status: status())?.number)
        XCTAssertNil(MobileGitHubLinks(repository: "example/alpha", status: status(), branch: "main")?.number)
    }

    func testThreadMatchSurvivesSyncAndOverridesProjectPR() throws {
        for url in [nil, "https://github.com/example/alpha/pull/42"] {
            let original = SessionSummary(id: "thread", projectId: UUID(), title: "Example", updatedAt: .now,
                                          isPinned: false, isArchived: false, pullRequestURL: url)
            let data = try JSONEncoder().encode(original)
            let session = try JSONDecoder().decode(SessionSummary.self, from: data)
            XCTAssertEqual(session.pullRequestURL, url)
            let links = MobileGitHubLinks(repository: "example/alpha", status: status(), session: session)
            XCTAssertEqual(links?.number, url == nil ? 21 : 42)
            XCTAssertEqual(links?.isProjectFallback, url == nil)
        }
    }
}
