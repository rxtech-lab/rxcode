import XCTest
@testable import RxCode

@MainActor
final class ContainerInspectionTests: XCTestCase {
    func testSelectionStartsInInspectorAndKeepsContextWhenExpanded() throws {
        let model = ContainersModel()
        let image = try XCTUnwrap(ContainerImageReference("nginx"))
        model.inspect(.tags(image))
        let selected = try XCTUnwrap(model.selection)
        XCTAssertTrue(model.inspectorPresented)
        XCTAssertNil(model.sheet)
        XCTAssertTrue(selected.showTags)
        selected.tag = image.tagged("stable")
        model.sheet = .detail
        model.inspect(.local(image), related: true)
        XCTAssertEqual(model.path.count, 2)
        model.back()
        XCTAssertTrue(model.selection === selected)
        model.sheet = nil
        XCTAssertTrue(model.inspectorPresented)
        XCTAssertEqual(model.selection?.tag?.version, "stable")
        model.inspect(.volume("cache"))
        XCTAssertEqual(model.path.count, 1)
        model.inspectorPresented = false
        XCTAssertNil(model.selection)
    }

    func testDeletingAnUnrelatedResourceDoesNotCloseTheInspector() {
        let model = ContainersModel()
        model.inspect(.volume("cache"))
        model.inspect(.container("web", .logs), related: true)
        model.removeFromInspector(.container("worker"))
        XCTAssertEqual(model.selection?.panel, .logs)
        model.removeFromInspector(.container("web"))
        XCTAssertEqual(model.selection?.page, .volume("cache"))
        model.removeFromInspector(.volume("cache"))
        XCTAssertFalse(model.inspectorPresented)
    }

    func testSharedTelemetryIsBoundedAndSeparatedByContainer() throws {
        let monitor = ContainerMonitor()
        let start = Date(timeIntervalSince1970: 10)
        for index in 0...60 {
            monitor.record([sample("web", 0.5, 10), sample("db", 1.25, 15), sample("web", 0.25, 8)],
                           at: start.addingTimeInterval(Double(index)))
        }
        let all = monitor.points(for: nil)
        XCTAssertEqual(all.count, 60)
        XCTAssertEqual(all.first?.id, start.addingTimeInterval(1))
        XCTAssertEqual(all.last?.cpu, 1.5)
        XCTAssertEqual(all.last?.memory, 23)
        XCTAssertEqual(monitor.points(for: "web").last?.memory, 8)
        XCTAssertEqual(monitor.points(for: "db").last?.cpu, 1.25)
        XCTAssertTrue(monitor.points(for: "worker").isEmpty)
    }

    private func sample(_ id: String, _ cpu: Double, _ memory: Int64) -> ContainerSample {
        .init(id: id, cpuUtilization: cpu, memoryUsageBytes: memory, memoryLimitBytes: 100,
              networkRxBytes: 0, networkTxBytes: 0, blockReadBytes: 0, blockWriteBytes: 0, numProcesses: 1)
    }
}
