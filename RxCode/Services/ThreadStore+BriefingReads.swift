import Foundation
import SwiftData
import RxCodeCore

extension ThreadStore {
    func fetchThreadSummary(sessionId: String) -> ThreadSummaryRecord? {
        var descriptor = FetchDescriptor<ThreadSummaryRecord>(
            predicate: #Predicate { $0.sessionId == sessionId }
        )
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first
    }

    func threadSummaryItem(sessionId: String) -> ThreadSummaryItem? {
        fetchThreadSummary(sessionId: sessionId)?.toItem()
    }

    func threadSummaryItems(projectId: UUID, branch: String) -> [ThreadSummaryItem] {
        let descriptor = FetchDescriptor<ThreadSummaryRecord>(
            predicate: #Predicate { $0.projectId == projectId && $0.branch == branch },
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        return ((try? context.fetch(descriptor)) ?? []).map { $0.toItem() }
    }

    func allThreadSummaryItems() -> [ThreadSummaryItem] {
        let descriptor = FetchDescriptor<ThreadSummaryRecord>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        return ((try? context.fetch(descriptor)) ?? []).map { $0.toItem() }
    }

    /// The day briefing for `branch` on the day containing `day`.
    func branchBriefingItem(projectId: UUID, branch: String, day: Date) -> BranchBriefingItem? {
        fetchBranchBriefing(id: BranchBriefingRecord.makeId(projectId: projectId, branch: branch, day: Self.startOfDay(day)))?
            .toItem()
    }

    /// Every briefing recorded for `branch`, one per day it was worked on.
    func branchBriefingItems(projectId: UUID, branch: String) -> [BranchBriefingItem] {
        fetchBranchBriefings(projectId: projectId, branch: branch).map { $0.toItem() }
    }

    func recentProjectBriefingItems(projectId: UUID, startingAt start: Date, before end: Date) -> [BranchBriefingItem] {
        let undated = Date.distantPast
        let descriptor = FetchDescriptor<BranchBriefingRecord>(
            predicate: #Predicate { $0.projectId == projectId && ($0.day ?? undated) >= start && ($0.day ?? undated) < end },
            sortBy: [SortDescriptor(\.day, order: .reverse), SortDescriptor(\.updatedAt, order: .reverse), SortDescriptor(\.id)]
        )
        return ((try? context.fetch(descriptor)) ?? []).map { $0.toItem() }
    }

    func projectBriefingRecords(projectId: UUID, branch: String?, offset: Int, limit: Int) -> [BranchBriefingRecord] {
        let predicate: Predicate<BranchBriefingRecord>
        if let branch {
            predicate = #Predicate { $0.projectId == projectId && $0.branch == branch }
        } else {
            predicate = #Predicate { $0.projectId == projectId }
        }
        var descriptor = FetchDescriptor<BranchBriefingRecord>(
            predicate: predicate,
            sortBy: [SortDescriptor(\.day, order: .reverse), SortDescriptor(\.updatedAt, order: .reverse), SortDescriptor(\.id)]
        )
        descriptor.fetchOffset = offset
        descriptor.fetchLimit = limit
        return (try? context.fetch(descriptor)) ?? []
    }

    /// The whole branch story: every day's briefing merged oldest first.
    func combinedBranchBriefing(projectId: UUID, branch: String) -> String? {
        branchBriefingItems(projectId: projectId, branch: branch)
            .combinedBriefing(projectId: projectId, branch: branch)
    }

    func allBranchBriefingItems() -> [BranchBriefingItem] {
        let descriptor = FetchDescriptor<BranchBriefingRecord>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        return ((try? context.fetch(descriptor)) ?? []).map { $0.toItem() }
    }
}
