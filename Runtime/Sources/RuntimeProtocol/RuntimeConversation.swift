import Foundation

/// Valid only on one host, during one boot and for one visibility scope.
/// A different epoch requires replacing the client's entire snapshot.
public struct RuntimeConversationCursor: Codable, Equatable, Sendable {
    public let epoch: UUID
    public let revision: UInt64

    public init(epoch: UUID, revision: UInt64) {
        self.epoch = epoch
        self.revision = revision
    }
}

public struct RuntimeConversation: Codable, Identifiable, Sendable {
    public let id: UUID
    public let title: String
    public private(set) var runIDs: [UUID]
    /// Only for looking up an existing Mac thread with a known mapping. Never a grouping key.
    public let legacyTaskIDs: [UUID]
    public private(set) var latest: RuntimeRun

    public func contains(_ reference: UUID) -> Bool {
        id == reference || runIDs.contains(reference)
    }

    public func updating(with turn: RuntimeRun) -> Self {
        var copy = self
        if turn.id != latest.id { copy.runIDs.append(turn.id) }
        copy.latest = turn
        copy.latest.events = []
        copy.latest.conversationID = id
        return copy
    }

    public init(id: UUID, turns: [RuntimeRun]) {
        precondition(!turns.isEmpty)
        self.id = id
        let firstLine = turns[0].submission.prompt.split(whereSeparator: \.isNewline).first ?? ""
        title = String(firstLine.prefix(120))
        runIDs = turns.map(\.id)
        var seen = Set<UUID>()
        legacyTaskIDs = turns.compactMap { run -> UUID? in
            guard turns[0].conversationID == nil || turns[0].conversationID == turns[0].id,
                  run.submission.conversationID == nil, let task = run.submission.taskID,
                  seen.insert(task).inserted else { return nil }
            return task
        }
        var head = turns[turns.count - 1]
        head.conversationID = id
        head.events = []
        latest = head
    }

    /// Rebuild from a journal or a legacy .runs response. A valid chain has a
    /// single successor and never crosses a workspace, identity or delegation boundary.
    public static func group(_ runs: [RuntimeRun]) -> [Self] {
        let byID = Dictionary(runs.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        var children = [UUID: [UUID]]()
        for run in byID.values {
            guard let parent = run.submission.parent, let previous = byID[parent], run.follows(previous)
            else { continue }
            if let declared = run.conversationID ?? run.submission.conversationID,
               let previousID = previous.conversationID ?? previous.submission.conversationID,
               declared != previousID { continue }
            children[parent, default: []].append(run.id)
        }
        // Corrupt forks start separate chains. Cycles without a root are opened
        // at the same deterministic point on every rebuild.
        let successors = children.compactMapValues { $0.count == 1 ? $0.first : nil }
        let hasParent = Set(successors.values)
        let ordered = byID.values.sorted { $0.id.uuidString < $1.id.uuidString }
        var visited = Set<UUID>()
        var claimed = Set<UUID>()
        var result: [Self] = []
        for root in ordered.filter({ !hasParent.contains($0.id) }) + ordered {
            guard !visited.contains(root.id) else { continue }
            let proposed = root.conversationID ?? root.submission.conversationID ?? root.id
            let id = (byID[proposed] == nil && !claimed.contains(proposed)) ? proposed : root.id
            claimed.insert(id)
            var turns: [RuntimeRun] = []
            var next: RuntimeRun? = root
            while let turn = next, visited.insert(turn.id).inserted {
                turns.append(turn)
                next = successors[turn.id].flatMap { byID[$0] }
            }
            result.append(Self(id: id, turns: turns))
        }
        return result.sorted(by: newestFirst)
    }

    public static func newestFirst(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.latest.created == rhs.latest.created { return lhs.id.uuidString < rhs.id.uuidString }
        return lhs.latest.created > rhs.latest.created
    }
}

extension RuntimeSubmission {
    public func canFollow(_ previous: Self) -> Bool {
        workspace == previous.workspace && agent == previous.agent && provider == previous.provider
            && delegatedBy == previous.delegatedBy && (delegatedBy == nil || model == previous.model)
    }

    /// Only an explicit link to the same personal chat can span native client sessions.
    public func switchesAgentClient(after previous: RuntimeRun) -> Bool {
        provider != previous.submission.provider && previous.isPersonalAgentMessage
            && agent == previous.submission.agent && workspace == nil && delegatedBy == nil
            && parent == previous.id && conversationID != nil && conversationID == previous.conversationID
    }
}

extension RuntimeRun {
    /// Only a finished personal turn with an explicit host conversation can
    /// continue from public history instead of a provider's native session.
    public var needsAgentChatRecovery: Bool {
        isPersonalAgentMessage && !isVoiceCall && !phase.active && conversationID != nil
            && session?.isEmpty != false
    }

    /// Older hosts with model switching only accept this subset of recoveries.
    public func canRetryPersonalLaunch(model: String?) -> Bool {
        isPersonalAgentMessage && conversationID != nil && phase == .failed && !isVoiceCall
            && session == nil && agentReadAt == nil && (submission.parent != nil || submission.model != model)
    }

    /// Journal recovery and incremental history must agree on which turns belong together.
    public func follows(_ previous: Self) -> Bool {
        guard submission.parent == previous.id else { return false }
        if submission.switchesAgentClient(after: previous) {
            return isPersonalAgentMessage && conversationID == previous.conversationID
        }
        return account == previous.account && submission.canFollow(previous.submission)
    }
}
