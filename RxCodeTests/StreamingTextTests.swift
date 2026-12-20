import RxCodeCore
import XCTest
@testable import RxCode

@MainActor
final class StreamingTextTests: XCTestCase {
    func testShortDeltasAppearOnNextTickWithoutWaitingForSpaces() {
        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let id = UUID().uuidString
        app.updateState(id) { $0.isStreaming = true }
        for delta in ["Checking", " the build.", "\n正在检查", " 👩🏽‍💻"] {
            app.applyTextDelta(delta, for: id)
            app.flushPendingUpdates(for: id)
            XCTAssertTrue(app.stateForSession(id).textDeltaBuffer.isEmpty)
        }
        XCTAssertEqual(app.stateForSession(id).messages.last?.content, "Checking the build.\n正在检查 👩🏽‍💻")
    }

    func testBurstIsPacedAndToolBoundaryFlushesExactlyOnce() throws {
        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let id = UUID().uuidString
        app.updateState(id) { $0.isStreaming = true }
        let text = String(repeating: "Run **checks** on `main` 👩🏽‍💻.\n", count: 12)
        app.applyTextDelta(text, for: id)
        app.flushPendingUpdates(for: id)
        let state = app.stateForSession(id)
        let first = try XCTUnwrap(state.messages.last?.content)
        XCTAssertFalse(first.isEmpty)
        XCTAssertFalse(state.textDeltaBuffer.isEmpty)
        XCTAssertEqual(first + state.textDeltaBuffer, text)
        app.beginToolCall(id: "build", name: "Bash", for: id)
        app.flushPendingUpdates(for: id)
        XCTAssertEqual(app.stateForSession(id).messages.first?.blocks.first?.text, text)
        XCTAssertTrue(app.stateForSession(id).textDeltaBuffer.isEmpty)
    }
}
