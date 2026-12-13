import Foundation
import XCTest
@testable import RxCode

final class InspectorProcessMonitorTests: XCTestCase {
    func testLiveTreeAndGuardedTermination() async throws {
        let shell = Process()
        shell.executableURL = URL(filePath: "/bin/zsh")
        shell.arguments = ["-c", "/bin/sleep 15 & wait"]
        try AgentProcessLifetime.run(shell)
        defer { if shell.isRunning { shell.terminate() } }

        let monitor = InspectorProcessMonitor()
        let pid = shell.processIdentifier
        let owner = InspectorProcess.Owner(session: "thread", title: "Test", source: "Terminal")
        var rows = await monitor.sample(owners: [pid: owner])
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(50))
            rows = await monitor.sample(owners: [pid: owner])
            if rows.contains(where: { $0.parent == pid && $0.name == "sleep" && $0.cpu != nil }) { break }
        }
        let child = try XCTUnwrap(rows.first { $0.parent == pid && $0.name == "sleep" })
        XCTAssertEqual(child.owner.session, "thread")
        XCTAssertNotNil(child.cpu)
        XCTAssertGreaterThan(child.memory, 0)
        XCTAssertFalse(rows.contains { $0.id.pid == getpid() || AgentProcessLifetime.isWatcher($0.id.pid) })

        let stale = InspectorProcess(id: .init(pid: child.id.pid, start: child.id.start + 1),
            parent: child.parent, path: child.path, owner: owner, memory: 0, cpu: nil, watts: nil, started: .now)
        do {
            try await monitor.terminate(stale)
            XCTFail("Should refuse a reused PID")
        } catch {
            XCTAssertEqual((error as? POSIXError)?.code, .ESRCH)
        }
        try await monitor.terminate(child)
        for _ in 0..<30 where shell.isRunning { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(shell.isRunning)
    }
}
