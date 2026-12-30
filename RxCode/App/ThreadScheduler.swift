import Foundation
import Observation
import RxCodeCore

/// Shared by all workspaces. A turn keeps its place through provider fallback
/// and session renames because its stream ID stays the same.
@MainActor @Observable
final class ThreadScheduler {
    private static let defaultsKey = "maxConcurrentThreads"
    private let defaults: UserDefaults
    private(set) var limit: Int
    private(set) var running: Set<UUID> = []
    private var waiting: [Waiter] = []

    private struct Waiter {
        let id: UUID
        let signal: AsyncStream<Void>.Continuation
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        limit = max(0, defaults.integer(forKey: Self.defaultsKey))
    }

    var queuedCount: Int { waiting.count }

    func position(of id: UUID) -> Int? {
        waiting.firstIndex { $0.id == id }.map { $0 + 1 }
    }

    /// Zero preserves the original unlimited behavior. Reducing the limit
    /// only affects future admissions, never a turn already in progress.
    func setLimit(_ value: Int) {
        limit = max(0, value)
        defaults.set(limit, forKey: Self.defaultsKey)
        admitWaitingTurns()
    }

    private var hasCapacity: Bool { limit == 0 || running.count < limit }

    /// Reserve synchronously before checkpointing so disk speed cannot reorder sends.
    func reserve(_ id: UUID) -> AsyncStream<Void>? {
        if hasCapacity {
            running.insert(id)
            return nil
        }
        let (stream, signal) = AsyncStream<Void>.makeStream()
        waiting.append(Waiter(id: id, signal: signal))
        return stream
    }

    func admitted(_ id: UUID, after wait: AsyncStream<Void>?) async -> Bool {
        if let wait { for await _ in wait {} }
        return !Task.isCancelled && running.contains(id)
    }

    func finish(_ id: UUID) {
        if running.remove(id) != nil {
            admitWaitingTurns()
        } else if let index = waiting.firstIndex(where: { $0.id == id }) {
            waiting.remove(at: index).signal.finish()
        }
    }

    private func admitWaitingTurns() {
        while hasCapacity, !waiting.isEmpty {
            let next = waiting.removeFirst()
            running.insert(next.id)
            next.signal.finish()
        }
    }
}

extension AppState {
    func queuePosition(for sessionID: String) -> Int? {
        if debatingCodingPlanIDs.contains(sessionID), let planID = UUID(uuidString: sessionID) {
            return codingPlanRooms[planID]?.runID.flatMap(core.threadScheduler.position)
        }
        return sessionActivity[sessionID]?.activeStreamId.flatMap(core.threadScheduler.position)
    }

    /// Waiting turns remain busy so Stop, follow-up messages and recovery
    /// work exactly as they do during a response. Only admitted turns run.
    @discardableResult
    func scheduleThreadTurn(
        _ id: UUID, sessionKey: String, tempFilePaths: [String],
        operation: @escaping @MainActor () async -> Void
    ) async -> UUID? {
        // Keep the personal agent available even when its own helpers fill every slot.
        let role = agentToolRole(forSession: sessionKey, turnID: id)
        let scheduler = role == .mainAgent ? nil : core.threadScheduler
        let wait = scheduler?.reserve(id)
        await beginTurnRecovery(sessionID: sessionKey, streamID: id)
        guard sessionStates[sessionKey]?.activeStreamId == id else {
            scheduler?.finish(id)
            for path in tempFilePaths { try? FileManager.default.removeItem(atPath: path) }
            return nil
        }
        sessionStates[sessionKey]?.streamTask = Task {
            defer {
                scheduler?.finish(id)
                for path in tempFilePaths { try? FileManager.default.removeItem(atPath: path) }
                agentTurnEnded(id, sessionKey: sessionKey)
            }
            let admitted = await scheduler?.admitted(id, after: wait) ?? !Task.isCancelled
            guard admitted, sessionStates[sessionKey]?.activeStreamId == id else { return }
            sessionStates[sessionKey]?.streamingStartDate = Date()
            await operation()
        }
        return id
    }
}
