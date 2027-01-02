import Foundation

/// A revision belongs to a single workspace on one Mac launch. Clients with
/// an expired baseline receive a replacement instead of an incomplete delta.
public struct BriefingHistoryRequest: Codable, Sendable {
    public let baseline: String?
    public let revision: String
    public let offset: Int
    public let days: Int?
    public let baselineDays: Int?

    public init(baseline: String?, revision: String, offset: Int = 0, days: Int? = nil, baselineDays: Int? = nil) {
        self.days = days
        self.baselineDays = baselineDays
        self.baseline = baseline
        self.revision = revision
        self.offset = offset
    }
}

public struct BriefingHistory: Sendable, Equatable {
    public let revision: String
    public let threads: [MobileThreadSummary]
    public let branches: [MobileBranchBriefing]

    public let days: Int?
    public let hasOlder: Bool

    public init(revision: String, threads: [MobileThreadSummary], branches: [MobileBranchBriefing],
                days: Int? = nil, hasOlder: Bool = false) {
        self.days = days
        self.hasOlder = hasOlder
        self.revision = revision
        self.threads = threads
        self.branches = branches
    }

    /// Page by activity day so a branch briefing and its threads stay together.
    func recent(_ days: Int?, calendar: Calendar = .current) -> Self {
        guard let days else { return self }
        var dates = Set(threads.map { calendar.startOfDay(for: $0.createdAt ?? $0.updatedAt) })
        dates.formUnion(branches.map { calendar.startOfDay(for: $0.day ?? $0.updatedAt) })
        let limit = max(1, days)
        guard dates.count > limit else {
            return Self(revision: revision, threads: threads, branches: branches, days: limit)
        }
        let cutoff = dates.sorted(by: >)[limit - 1]
        return Self(revision: revision,
                    threads: threads.filter { ($0.createdAt ?? $0.updatedAt) >= cutoff },
                    branches: branches.filter { ($0.day ?? $0.updatedAt) >= cutoff },
                    days: limit, hasOlder: true)
    }

    public struct Changes: Codable, Sendable {
        let days: Int?
        let baselineDays: Int?
        let hasOlder: Bool?
        let revision: String
        let baseline: String?
        let threads: [MobileThreadSummary]
        let branches: [MobileBranchBriefing]
        let deletedThreads: Set<String>
        let deletedBranches: Set<String>
    }

    public func changes(from previous: Self?) -> Changes {
        let oldThreads = Dictionary((previous?.threads ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let oldBranches = Dictionary((previous?.branches ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return Changes(
            days: days, baselineDays: previous?.days, hasOlder: hasOlder,
            revision: revision, baseline: previous?.revision,
            threads: threads.filter { oldThreads[$0.id] != $0 },
            branches: branches.filter { oldBranches[$0.id] != $0 },
            deletedThreads: Set(oldThreads.keys).subtracting(threads.map(\.id)),
            deletedBranches: Set(oldBranches.keys).subtracting(branches.map(\.id))
        )
    }

    public static func applying(_ changes: Changes, to previous: Self?) throws -> Self {
        guard let baseline = changes.baseline else {
            return Self(revision: changes.revision, threads: changes.threads, branches: changes.branches,
                        days: changes.days, hasOlder: changes.hasOlder == true)
        }
        guard let previous, previous.revision == baseline, previous.days == changes.baselineDays else { throw CocoaError(.fileReadCorruptFile) }
        let replacedThreads = changes.deletedThreads.union(changes.threads.map(\.id))
        let replacedBranches = changes.deletedBranches.union(changes.branches.map(\.id))
        return Self(revision: changes.revision,
                    threads: (changes.threads + previous.threads.filter { !replacedThreads.contains($0.id) })
                        .sorted { $0.updatedAt > $1.updatedAt },
                    branches: (changes.branches + previous.branches.filter { !replacedBranches.contains($0.id) })
                        .sorted { $0.updatedAt > $1.updatedAt },
                    days: changes.days, hasOlder: changes.hasOlder == true)
    }

    @concurrent public static func decode(_ data: Data, over previous: Self?) async throws -> Self {
        try applying(JSONDecoder().decode(Changes.self, from: data), to: previous)
    }
}

/// The autopilot reply already carries opaque Data. Split the JSON before
/// wrapping it so even a large history stays below the relay's frame limit.
public actor BriefingHistoryTransfer {
    public static let chunkBytes = 768 * 1024
    private var previous: BriefingHistory?
    private var current: BriefingHistory?
    private var encoded: (baseline: String?, days: Int?, baselineDays: Int?, data: Data)?

    public init() {}

    public func chunk(_ request: BriefingHistoryRequest, history: BriefingHistory) throws -> Data {
        guard request.revision == history.revision, request.offset >= 0,
              request.offset.isMultiple(of: Self.chunkBytes) else { throw CocoaError(.fileReadCorruptFile) }
        if current?.revision != history.revision {
            previous = current
            current = history
            encoded = nil
        }
        let base = request.baseline == history.revision ? history :
            (previous?.revision == request.baseline ? previous : nil)
        if encoded == nil || encoded?.baseline != base?.revision || encoded?.days != request.days
            || encoded?.baselineDays != request.baselineDays {
            let changes = history.recent(request.days).changes(from: base?.recent(request.baselineDays))
            encoded = (base?.revision, request.days, request.baselineDays, try JSONEncoder().encode(changes))
        }
        guard let data = encoded?.data, request.offset <= data.count else { throw CocoaError(.fileReadCorruptFile) }
        return data.subdata(in: request.offset..<min(request.offset + Self.chunkBytes, data.count))
    }
}
