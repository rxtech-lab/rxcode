import Foundation
import Testing
@testable import RxCodeSync

@Suite("Release sync traffic diagnostics")
struct SyncTrafficTests {
    @Test func labelsExcludePeerInput() {
        func type(_ payload: Payload, active: String? = nil) -> String {
            SyncTraffic.Key(payload, stage: .handle, path: .relay, outcome: .ok, activeSessionID: active).type
        }
        #expect(type(.unknown(type: "sensitive input")) == "unknown")
        let update = Payload.sessionUpdate(.init(sessionID: "private", kind: .messageUpdated))
        #expect(type(update, active: "private") == "session_update.messageUpdated.active")
        #expect(type(update, active: "other") == "session_update.messageUpdated.background")
        #expect(type(.snapshot(.init(projects: [], sessions: []))) == "snapshot.workspace")
        #expect(type(.snapshot(.init(projects: [], sessions: [], activeSessionID: "private",
                                    activeSessionMessages: []))) == "snapshot.history")
    }

    @Test func timingsAndSampledVolume() {
        var stats = SyncTraffic.Stats()
        stats.record(.microseconds(500))
        stats.record(.milliseconds(100))
        stats.record(.seconds(2))
        #expect(stats.count == 3)
        #expect(stats.totalMS == 2100.5)
        #expect(stats.maxMS == 2000)
        #expect(stats.estimatedBytes == nil)
        stats.addSize(10)
        stats.addSize(90)
        #expect(stats.maxBytes == 90)
        #expect(stats.estimatedBytes == 150)
    }
}
