import Foundation
import os

/// One summary per active bucket, even when a burst stops before the window ends.
/// Never use peer-supplied strings as labels in public release logs.
@MainActor
public final class SyncTraffic {
    public static let shared = SyncTraffic()
    private let logger = Logger(subsystem: "app.rxlab.flowcy.code", category: "SyncTraffic")

    public enum Stage: String, Sendable {
        case send, handle, prepareBroadcast, prepareRequested, prepareAction, waitForHistory
    }

    public enum Outcome: String, Sendable {
        case ok, failed, timeout, stale, unchangedHub, noTrackedChanges, metricsOnly
        case duplicateMessage, missingMessage
    }

    struct Key: Hashable {
        let stage: Stage
        let path: ConnectionPathKind
        let type: String
        let outcome: Outcome

        init(_ payload: Payload, stage: Stage, path: ConnectionPathKind, outcome: Outcome, activeSessionID: String?) {
            self.stage = stage
            self.path = path
            self.outcome = outcome
            switch payload {
            case .unknown:
                type = "unknown"
            case .sessionUpdate(let update):
                let scope = activeSessionID == update.sessionID ? "active" : "background"
                type = "session_update.\(update.kind.rawValue).\(scope)"
            case .snapshot(let snapshot):
                type = snapshot.activeSessionMessages == nil ? "snapshot.workspace" : "snapshot.history"
            case .requestSnapshot(let request):
                type = request.activeSessionID == nil ? "request_snapshot.workspace" : "request_snapshot.history"
            default:
                type = payload.logName
            }
        }
    }

    struct Stats {
        var count = 0
        var totalMS = 0.0
        var maxMS = 0.0
        var samples = 0
        var sampledBytes = 0
        var maxBytes = 0
        var lastSample: ContinuousClock.Instant?

        mutating func record(_ duration: Duration) {
            let parts = duration.components
            let ms = Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
            count += 1
            totalMS += ms
            maxMS = max(maxMS, ms)
        }

        mutating func addSize(_ bytes: Int) {
            samples += 1
            sampledBytes += bytes
            maxBytes = max(maxBytes, bytes)
        }

        var estimatedBytes: Int? {
            samples > 0 ? sampledBytes * count / samples : nil
        }
    }

    private var buckets: [Key: Stats] = [:]
    private var windowStart: ContinuousClock.Instant?
    private var sampling = false

    public func record(_ payload: Payload, stage: Stage, path: ConnectionPathKind, since start: ContinuousClock.Instant,
                       outcome: Outcome = .ok, activeSessionID: String? = nil, budgetBytes: Int? = nil) {
        let now = ContinuousClock.now
        if windowStart == nil {
            windowStart = now
            Task {
                try? await Task.sleep(for: .seconds(10))
                flush()
            }
        }
        let key = Key(payload, stage: stage, path: path, outcome: outcome, activeSessionID: activeSessionID)
        buckets[key, default: Stats()].record(start.duration(to: now))
        if let budgetBytes {
            buckets[key]?.addSize(budgetBytes)
            return
        }
        // The bridge owns the encoded buffer. Bound extra work to one off-main
        // encode at a time, never queue payloads or re-encode whole snapshots.
        guard stage == .send, outcome == .ok, !sampling else { return }
        if case .snapshot = payload { return }
        if let last = buckets[key]?.lastSample, now - last < .seconds(2) { return }
        buckets[key]?.lastSample = now
        sampling = true
        let window = windowStart
        Task {
            let bytes = await Self.jsonSize(payload)
            sampling = false
            if window == windowStart, let bytes { buckets[key]?.addSize(bytes) }
        }
    }

    @concurrent private static func jsonSize(_ payload: Payload) async -> Int? {
        try? JSONEncoder().encode(payload).count
    }

    private func flush() {
        guard let windowStart else { return }
        let seconds = max(1, windowStart.duration(to: .now).components.seconds)
        for (key, stats) in buckets {
            let size = stats.estimatedBytes.map {
                " est_json_bytes=\($0) samples=\(stats.samples) max_sample_bytes=\(stats.maxBytes)"
            } ?? ""
            logger.notice("window_s=\(seconds) stage=\(key.stage.rawValue, privacy: .public) path=\(key.path.rawValue, privacy: .public) type=\(key.type, privacy: .public) outcome=\(key.outcome.rawValue, privacy: .public) count=\(stats.count) avg_ms=\(stats.totalMS / Double(stats.count), format: .fixed(precision: 2)) max_ms=\(stats.maxMS, format: .fixed(precision: 2))\(size, privacy: .public)")
        }
        buckets.removeAll(keepingCapacity: true)
        self.windowStart = nil
    }
}
