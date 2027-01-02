import CryptoKit
import Foundation
import OSLog
import RxCodeChatKit
import RxCodeCore
import RxCodeSync

/// A displayed transcript can span a gap when the Mac has produced more than
/// one page since the last visit. Page from the start of the fresh suffix.
nonisolated struct MobileAgentHistory: Codable, Sendable {
    var messages: [ChatMessage] = []
    var nextPageBefore: UUID?
    var relay: MobileAgentRelayHistory?

    static func merging(_ incoming: ChatMessage, into cached: ChatMessage) -> ChatMessage {
        var message = !incoming.isResponseComplete && cached.isResponseComplete ? cached : incoming
        message.mergeAgentBubbleDeletions(cached.deletedAgentBubbles)
        message.mergeAgentBubbleDeletions(incoming.deletedAgentBubbles)
        if cached.agentHasRead == true {
            message.agentHasRead = true
            message.agentReadAt = cached.agentReadAt ?? message.agentReadAt
        }
        return message
    }

    /// Events arriving during the cache read may skip entire turns. They
    /// update individual messages, unlike a contiguous page from the Mac.
    mutating func mergeLive(_ live: [ChatMessage]) {
        var updates = Dictionary(live.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        for index in messages.indices {
            if let update = updates.removeValue(forKey: messages[index].id) {
                messages[index] = Self.merging(update, into: messages[index])
            }
        }
        let additions = live.compactMap { updates.removeValue(forKey: $0.id) }
        guard let first = additions.first else { return }
        nextPageBefore = first.id
        for message in additions {
            if let last = messages.last, message.timestamp < last.timestamp {
                MobileAgentRelayHistory.insert(message, in: &messages)
            } else {
                messages.append(message)
            }
        }
    }

    mutating func apply(_ page: [ChatMessage], hasMore: Bool, before anchor: UUID? = nil) {
        let end: Int
        if let anchor {
            guard nextPageBefore == anchor, let index = messages.firstIndex(where: { $0.id == anchor }) else { return }
            end = index
        } else {
            end = messages.endIndex
        }
        guard let first = page.first, let last = page.last else {
            if anchor != nil || messages.isEmpty { nextPageBefore = nil }
            return
        }
        let previous = messages[..<end]
        let ids = Set(page.map(\.id))
        let overlap = previous.firstIndex { ids.contains($0.id) }
        let prefix = hasMore ? previous[..<(overlap ?? end)] : previous[..<0]
        // A snapshot can arrive after a live append for the same thread.
        let liveSuffix = anchor == nil
            ? previous.lastIndex(where: { $0.id == last.id }).map { previous[previous.index(after: $0)...] }
            : nil
        // A refreshed tail can reuse the part of history already synchronized.
        // A disjoint tail stays visible alongside the cache while we fill the gap.
        if !hasMore {
            nextPageBefore = nil
        } else if prefix.isEmpty || overlap.map({ previous[$0].id }) != first.id
                    || (nextPageBefore != nil && !prefix.contains { $0.id == nextPageBefore }) {
            // Replay may already have delivered this entire page. Without
            // an earlier cached prefix, the Mac's hasMore still applies.
            nextPageBefore = first.id
        }
        let cachedByID = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let refreshed = page.map { incoming in
            guard let cached = cachedByID[incoming.id] else { return incoming }
            return Self.merging(incoming, into: cached)
        }
        let suffix = liveSuffix ?? messages[end...]
        messages = prefix + refreshed + suffix.filter { !ids.contains($0.id) }
    }
}

/// Serializes disk operations so a delayed write cannot undo a newer save or an unpair.
nonisolated final class MobileAgentHistoryCache: Sendable {
    private let io = DispatchQueue(label: "app.rxlab.rxcode.mobile.agent-history", qos: .utility)
    private let root: URL

    init(root: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("AgentHistory", isDirectory: true)) {
        self.root = root
    }

    private func file(peer: String, session: String?) -> URL {
        let name = session.map { SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined() } ?? "hub"
        return root.appendingPathComponent(peer, isDirectory: true).appendingPathComponent(name + ".json")
    }

    func load<T: Decodable & Sendable>(_ type: T.Type, peer: String, session: String? = nil) async -> T? {
        await withCheckedContinuation { continuation in
            io.async {
                let value = (try? Data(contentsOf: self.file(peer: peer, session: session)))
                    .flatMap { try? JSONDecoder().decode(type, from: $0) }
                continuation.resume(returning: value)
            }
        }
    }

    func save<T: Encodable & Sendable>(_ value: T, peer: String, session: String? = nil) {
        io.async {
            let url = self.file(peer: peer, session: session)
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(value).write(to: url, options: [.atomic, .completeFileProtection])
            } catch {
                Logger(subsystem: "com.idealapp.RxCodeMobile", category: "AgentHistory")
                    .error("Could not save agent history: \(error.localizedDescription)")
            }
        }
    }

    func remove(peer: String, session: String) {
        io.async { try? FileManager.default.removeItem(at: self.file(peer: peer, session: session)) }
    }

    func prune(keeping peers: Set<String>) {
        io.async {
            let directories = (try? FileManager.default.contentsOfDirectory(at: self.root, includingPropertiesForKeys: nil)) ?? []
            for directory in directories where !peers.contains(directory.lastPathComponent) {
                try? FileManager.default.removeItem(at: directory)
            }
        }
    }
}

extension MobileAppState {
    func restoreAgentHub(for peer: String) {
        guard !peer.isEmpty else { return }
        Task {
            guard var saved = await agentHistoryCache.load(AgentHubSnapshot.self, peer: peer),
                  pairedDesktopPubkey == peer, !receivedLiveAgentHub else { return }
            for index in saved.agents.indices {
                saved.agents[index].isStreaming = false
                saved.agents[index].isUsingComputer = false
            }
            agentHub = saved
            synchronizePets(from: peer)
        }
    }

    /// A directory row may disappear or switch desktops while its disk read is in flight.
    struct AgentHistoryKey: Hashable {
        let peer: String
        let agentID: UUID
        let session: String
        let clearID: UUID?
    }

    func agentHistoryKey(for id: UUID) -> AgentHistoryKey? {
        guard isPaired, let agent = agentHub.agent(id: id), let primary = agent.primarySessionId else { return nil }
        let session = resolveSessionID(primary)
        guard !MobileDraftSessionID.isDraft(session), !restoredThreadHistories.contains(session) else { return nil }
        return AgentHistoryKey(peer: pairedDesktopPubkey, agentID: id, session: session,
                               clearID: agent.profile.lastMessageClearID)
    }

    func restoreAgentHistory(_ saved: MobileAgentHistory, for key: AgentHistoryKey) {
        guard agentHistoryKey(for: key.agentID) == key else { return }
        installThreadHistory(saved, session: key.session)
    }

    func restoreThreadHistory(session: String, peer: String) async {
        guard !restoredThreadHistories.contains(session) else { return }
        let saved = await agentHistoryCache.load(MobileAgentHistory.self, peer: peer, session: session)
        guard pairedDesktopPubkey == peer, activeSessionID == session else { return }
        installThreadHistory(saved, session: session)
    }

    private func installThreadHistory(_ saved: MobileAgentHistory?, session: String) {
        guard restoredThreadHistories.insert(session).inserted else { return }
        var history = saved ?? MobileAgentHistory()
        if let savedRelay = saved?.relay {
            var relay = savedRelay
            // Older caches can have a valid replay cursor but no paging
            // anchor and only hidden activity. Recover from a fresh page.
            if relay.snapshotRevision != nil, history.nextPageBefore == nil,
               hasNoVisibleAgentTurn(history.messages) {
                relay.needsSnapshot = true
            }
            if let live = agentRelayHistory[session] {
                relay.messageRevisions.merge(live.messageRevisions, uniquingKeysWith: max)
                if let revision = live.streamingRevision { _ = relay.acceptStreamingRevision(revision) }
            }
            agentRelayHistory[session] = relay
        }
        // Live events received during the read take precedence. Subscribing
        // next will establish which part of the transcript is complete.
        if let live = messagesBySession[session], !live.isEmpty {
            history.mergeLive(live)
        }
        if saved != nil || messagesBySession[session] != nil {
            messagesBySession[session] = history.messages
            setThreadHistoryAnchor(history.nextPageBefore, session: session)
            if saved?.messages != history.messages || saved?.nextPageBefore != history.nextPageBefore {
                saveThreadHistory(session: session)
            }
        }
    }

    func applyThreadHistoryPage(_ messages: [ChatMessage], hasMore: Bool, session: String,
                                before anchor: UUID? = nil, agentRelayRevision: UInt64? = nil) {
        let existing = messagesBySession[session] ?? []
        var history = MobileAgentHistory(messages: existing, nextPageBefore: threadHistoryAnchors[session])
        var relayCheckpointChanged = false
        if anchor == nil, let revision = agentRelayRevision {
            var relay = agentRelayHistory[session] ?? MobileAgentRelayHistory()
            // The snapshot carries a floor captured before loading the page.
            // Keep per-message revisions newer than that floor on either path.
            guard revision >= (relay.snapshotRevision ?? 0) else { return }
            let newer = existing.filter { (relay.messageRevisions[$0.id] ?? 0) > revision }
            let newerByID = Dictionary(uniqueKeysWithValues: newer.map { ($0.id, $0) })
            history.apply(messages.map { message in
                guard var newer = newerByID[message.id] else { return message }
                newer.mergeAgentBubbleDeletions(message.deletedAgentBubbles)
                return newer
            }, hasMore: hasMore)
            let retained = Set(history.messages.map(\.id))
            for message in newer where !retained.contains(message.id) {
                MobileAgentRelayHistory.insert(message, in: &history.messages)
            }
            relayCheckpointChanged = relay.snapshotRevision != revision || relay.needsSnapshot
            relay.snapshotRevision = revision
            if relay.requiredSnapshotRevision.map({ revision >= $0 }) ?? true {
                relay.requiredSnapshotRevision = nil
                relay.needsSnapshot = false
            }
            agentRelayHistory[session] = relay
        } else {
            history.apply(messages, hasMore: hasMore, before: anchor)
        }
        let changed = messagesBySession[session] != history.messages
            || threadHistoryAnchors[session] != history.nextPageBefore || relayCheckpointChanged
        if messagesBySession[session] != history.messages {
            messagesBySession[session] = history.messages
        }
        setThreadHistoryAnchor(history.nextPageBefore, session: session)
        if changed { saveThreadHistory(session: session) }
        loadEarlierIfNoVisibleTurn(session: session)
    }

    private func hasNoVisibleAgentTurn(_ messages: [ChatMessage]) -> Bool {
        !messages.contains(where: { $0.role == .user })
            && ChatTranscriptListItem.items(for: messages, agentConversation: true).isEmpty
    }

    func loadEarlierIfNoVisibleTurn(session: String) {
        // A page of hidden agent activity leaves no scroll target. Stop as
        // soon as the user has a visible turn and can page by scrolling.
        if threadHistoryAnchors[session] != nil, activeSessionID == session, let messages = messagesBySession[session],
           agentHub.agents.contains(where: { $0.primarySessionId == session }),
           hasNoVisibleAgentTurn(messages) {
            Task { if activeSessionID == session { await loadMoreMessages(sessionID: session) } }
        }
    }

    private func setThreadHistoryAnchor(_ anchor: UUID?, session: String) {
        threadHistoryAnchors[session] = anchor
        let hasMore = sessionsWithMoreMessages.contains(session)
        if anchor != nil, !hasMore {
            sessionsWithMoreMessages.insert(session)
        } else if anchor == nil, hasMore {
            sessionsWithMoreMessages.remove(session)
        }
    }

    func applyAgentMessageDeletion(_ deletion: AgentMessageDeletion, session: String) {
        applyAgentMessageDeletions([deletion.messageID: [deletion.key]], session: session)
    }

    func applyAgentMessageDeletions(_ deletions: [UUID: Set<String>], session: String) {
        guard !deletions.isEmpty, var messages = messagesBySession[session] else { return }
        for index in messages.indices {
            messages[index].mergeAgentBubbleDeletions(deletions[messages[index].id])
        }
        if messagesBySession[session] != messages {
            messagesBySession[session] = messages
            saveThreadHistory(session: session)
        }
    }

    func saveThreadHistory(session: String) {
        guard restoredThreadHistories.contains(session), !pairedDesktopPubkey.isEmpty,
              let messages = messagesBySession[session] else { return }
        dirtyThreadHistories.remove(session)
        let history = MobileAgentHistory(messages: messages, nextPageBefore: threadHistoryAnchors[session],
                                         relay: agentRelayHistory[session])
        agentHistoryCache.save(history, peer: pairedDesktopPubkey, session: session)
    }

    func saveThreadHistoryAfterMessageUpdate(session: String, isStreaming: Bool) {
        guard restoredThreadHistories.contains(session) else { return }
        guard isStreaming else {
            saveThreadHistory(session: session)
            return
        }
        dirtyThreadHistories.insert(session)
        guard threadHistorySaveTask == nil else { return }
        threadHistorySaveTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            flushThreadHistorySaves()
        }
    }

    func flushThreadHistorySaves() {
        threadHistorySaveTask?.cancel()
        threadHistorySaveTask = nil
        let sessions = dirtyThreadHistories
        dirtyThreadHistories.removeAll()
        for session in sessions { saveThreadHistory(session: session) }
    }
}
