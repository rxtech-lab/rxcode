import XCTest
@testable import RxCode

final class PromptSuggestionTests: XCTestCase {
    func testStarterContextIncludesRecentCommitsWithoutChatHistory() {
        let context = PromptSuggestionService.ProjectContext(
            projectName: "Editor", recentThreadTitles: [], repositoryRoot: nil
        )
        let prompt = PromptSuggestionService.starterPrompt(for: context, subjects: ["Restore draft on launch"])
        XCTAssertTrue(prompt.contains("Editor"))
        XCTAssertTrue(prompt.contains("Restore draft on launch"))
    }

    func testStarterContextBoundsLocalHistory() {
        let context = PromptSuggestionService.ProjectContext(
            projectName: "Editor",
            recentThreadTitles: [String(repeating: "a", count: 140) + "overflow"] + (1...8).map { "Thread \($0)" },
            repositoryRoot: nil
        )
        let prompt = PromptSuggestionService.starterPrompt(for: context, subjects: (1...6).map { "Commit \($0)" })
        XCTAssertTrue(prompt.contains("Thread 7"))
        XCTAssertTrue(prompt.contains("Commit 5"))
        XCTAssertFalse(prompt.contains("overflow"))
        XCTAssertFalse(prompt.contains("Thread 8"))
        XCTAssertFalse(prompt.contains("Commit 6"))
    }

    func testSuggestionsHaveUniqueVisibleLabels() {
        let prefix = String(repeating: "a", count: 140)
        XCTAssertEqual(
            PromptSuggestionService.clean(["  • Check tests ", "check tests", "", prefix + "1", prefix + "2", "Review", "Extra"]),
            ["Check tests", prefix, "Review"]
        )
    }
}
