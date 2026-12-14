import Foundation
import XCTest
@testable import RxCode

final class ThreadSearchIncrementalTests: XCTestCase {
    func testRepeatedSaveAppendAndTruncate() {
        let project = UUID()
        var calls = [String]()
        func embed(_ text: String) -> [Float]? {
            calls.append(text)
            return [1]
        }
        let first = ThreadSearchService.updateChunks(
            previous: [], texts: ["title", "body"], projectId: project, embed: embed
        )
        calls.removeAll()
        let same = ThreadSearchService.updateChunks(
            previous: first.chunks, texts: ["title", "body"], projectId: project, embed: embed
        )
        XCTAssertTrue(same.changed.isEmpty && same.removed.isEmpty)
        let appended = ThreadSearchService.updateChunks(
            previous: same.chunks, texts: ["title", "body", "tail"], projectId: project, embed: embed
        )
        XCTAssertEqual(calls, ["tail"])
        XCTAssertEqual(appended.changed.map(\.index), [2])
        let edited = ThreadSearchService.updateChunks(
            previous: appended.chunks, texts: ["new", "body"], projectId: project, embed: embed
        )
        XCTAssertEqual(calls, ["tail", "new"])
        XCTAssertEqual(edited.changed.map(\.index), [0])
        XCTAssertEqual(edited.removed, [2])
    }

    func testMissingVectorIsRetriedAndProjectMoveReusesVectors() {
        let first = ThreadSearchService.updateChunks(
            previous: [], texts: ["a", "b"], projectId: UUID()
        ) { $0 == "a" ? nil : [2] }
        let moved = ThreadSearchService.updateChunks(
            previous: first.chunks, texts: ["a", "b"], projectId: UUID()
        ) { text in
            XCTAssertEqual(text, "a")
            return [1]
        }
        XCTAssertEqual(moved.changed.map(\.index), [0, 1])
        XCTAssertEqual(moved.chunks.map(\.vector), [[1], [2]])
    }
}
