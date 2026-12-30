import Foundation
import Observation
import RuntimeProtocol
import RxCodeChatKit
import RxCodeCore
import RxCodeSync

/// One selection on one paired host. The view can go away while an acknowledgement
/// is in flight without handing an unsent draft or retry to a different selection.
@MainActor @Observable
final class MobileRuntimeChatSource: MobileChatSource {
    let session: PairedRuntimeSession
    let workspaceID: UUID
    private let taskID: UUID?
    private let taskPermissionMode: RuntimePermissionMode?
    private(set) var conversationID: UUID?
    private(set) var messages: [ChatMessage] = []
    private(set) var isLoading: Bool
    private(set) var queue: [QueuedUserMessage] = []
    private(set) var busy = false
    private(set) var offline = false
    private(set) var retry: RuntimeSubmission?
    private(set) var selectedAgentID: UUID?
    private(set) var selection: RemoteAgentSelection?
    var draft: String
    var error: String?
    private var timeline: [RuntimeRun] = []
    private static let pageSize = 24
    private var firstVisibleTurn = 0
    private(set) var isLoadingMore = false
    private var queuedAfter: UUID?
    private var revision = 0
    private var revoked = false

    init(session: PairedRuntimeSession, workspaceID: UUID, conversation: RuntimeConversation?, task: ProjectTask? = nil) {
        self.session = session
        self.workspaceID = workspaceID
        taskID = task?.id
        taskPermissionMode = task?.agent.permissionMode?.runtimeOverride
        conversationID = conversation?.id
        isLoading = conversation != nil
        draft = task.map { [$0.title, $0.details].filter { !$0.isEmpty }.joined(separator: "\n\n") } ?? ""
        if let submission = conversation?.latest.submission {
            selectedAgentID = submission.agent
            selection = RemoteAgentSelection(machineID: session.machine.id, client: submission.provider, model: submission.model)
        } else {
            selection = RemoteAgentSelection(session.modelSections.first?.models.first?.id)
        }
    }

    var peer: String { session.machine.id }
    var canDeleteSentMessages: Bool { hasAccess && conversationID != nil }
    var runtimePromptDeletions: RuntimePromptDeletions? { session.promptDeletions }
    var workspace: RuntimeWorkspace? { session.folders.first { $0.id == workspaceID } }
    var markdownBaseURL: URL? {
        guard let workspace else { return nil }
        var parts = URLComponents()
        parts.scheme = "rxcode-workspace"
        parts.path = workspace.path + "/"
        return parts.url
    }
    var latest: RuntimeRun? { timeline.last }
    var isStreaming: Bool { latest?.phase.active == true }
    var hasMore: Bool { firstVisibleTurn > 0 }

    /// Keep the native transcript's visible window small even when an older
    /// runtime returns the complete chain. Existing message IDs stay anchored.
    func loadMore() async {
        guard hasAccess, !isLoading, hasMore, !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        let end = firstVisibleTurn
        let start = max(0, end - Self.pageSize)
        let earlier = timeline[start..<end]
        let rows = await Task.detached(priority: .userInitiated) { earlier.flatMap(\.projectMessages) }.value
        guard hasAccess, !Task.isCancelled, firstVisibleTurn == end else { return }
        messages.insert(contentsOf: rows, at: 0)
        firstVisibleTurn = start
    }
    var hasAccess: Bool {
        !revoked && session.isPaired && session.status?.allows(.conversations) == true && workspace != nil
    }
    var available: Bool { hasAccess && session.isOnline && !offline && !busy && !isLoading }
    var canSend: Bool {
        guard available, retry == nil, let selection, selection.machineID == peer,
              session.status?.installed.contains(selection.client) == true else { return false }
        guard let latest else { return conversationID == nil }
        return (latest.phase.active || latest.session != nil)
            && (latest.submission.delegatedBy == nil || session.status?.allows(.subagents) == true)
    }
    var canChangeModel: Bool {
        available && !isStreaming && retry == nil && queue.isEmpty && selectedAgentID == nil
    }
    var modelSections: [AgentModelSection] {
        guard let provider = latest?.submission.provider else { return session.modelSections }
        // The provider owns the resumable session. Switching providers requires a new thread.
        return session.modelSections.filter { RemoteAgentSelection($0.models.first?.id)?.client == provider }
    }

    func chooseModel(_ id: String) {
        guard canChangeModel, modelSections.contains(where: { $0.models.contains { $0.id == id } }),
              let choice = RemoteAgentSelection(id), choice.machineID == peer else { return }
        selection = choice
    }

    func runAs(_ id: UUID?) {
        guard conversationID == nil, available, retry == nil else { return }
        if let id {
            guard let agent = session.agents.first(where: { $0.id == id }) else { return }
            selection = .init(machineID: peer, client: agent.provider, model: agent.model)
        } else {
            selection = RemoteAgentSelection(session.modelSections.first?.models.first?.id)
        }
        selectedAgentID = id
    }

    var permissions: [PendingConfirmationPayload] {
        guard hasAccess, session.status?.allows(.approvals) == true,
              let approval = latest?.pending, let conversationID else { return [] }
        return [approval.mobileCard(sessionID: conversationID.uuidString, projectID: workspaceID, title: session.machine.name)]
    }

    func revoke() {
        revoked = true
        revision += 1
        draft = ""
        error = nil
        retry = nil
        queue.removeAll()
        timeline.removeAll()
        firstVisibleTurn = 0
        messages.removeAll()
    }

    func subscribe(agent: Bool) async {
        while !Task.isCancelled, hasAccess {
            await refresh()
            do { try await Task.sleep(for: .seconds(isStreaming ? 1 : 3)) } catch { break }
        }
    }

    func refresh(markRead: Bool = true) async {
        guard hasAccess, !busy, let conversationID else { return }
        revision += 1
        let request = revision
        do {
            let history = try await session.history(for: conversationID, updating: timeline, markRead: markRead)
            guard request == revision, !Task.isCancelled, hasAccess else { return }
            guard !history.isEmpty, history.allSatisfy({ $0.submission.workspace == workspaceID }) else {
                throw RuntimeFailure(String(localized: "Conversation unavailable."))
            }
            let changed = latest?.id != history.last?.id
            if changed || latest?.events.last?.id != history.last?.events.last?.id || latest?.phase != history.last?.phase
                || latest?.pending != history.last?.pending || latest?.session != history.last?.session {
                // Only the previous head and subsequent turns can still change.
                let start = timeline.isEmpty ? max(0, history.count - Self.pageSize) : timeline.count - 1
                guard start < history.count else { throw RuntimeFailure(String(localized: "Conversation changed.")) }
                let tail = history[start...]
                let rows = await Task.detached(priority: .userInitiated) { tail.flatMap(\.projectMessages) }.value
                guard request == revision, !Task.isCancelled, hasAccess else { return }
                if let previous = latest, let index = messages.lastIndex(where: { $0.id == previous.submission.id }) {
                    messages.replaceSubrange(index..., with: rows)
                } else {
                    firstVisibleTurn = start
                    messages = rows
                }
                timeline = history
            }
            isLoading = false
            offline = false
            if let retry, history.contains(where: { $0.submission == retry }) {
                acknowledge(retry)
            }
            if changed, let submission = latest?.submission {
                selectedAgentID = submission.agent
                selection = .init(machineID: peer, client: submission.provider, model: submission.model)
            }
            await sendNextIfReady()
        } catch {
            guard request == revision, !Task.isCancelled, hasAccess else { return }
            isLoading = false
            offline = true
        }
    }

    func send(_ text: String, projects: [UUID] = [], cloudProjects: [String] = [], resume: Bool = false) async -> Bool {
        guard canSend, !text.isEmpty, projects.isEmpty, cloudProjects.isEmpty else { return false }
        if isStreaming || !queue.isEmpty {
            guard !resume else { return false }
            if queue.isEmpty { queuedAfter = latest?.id }
            queue.append(.init(id: UUID(), text: text))
            clearDraft(ifMatching: text)
            return true
        }
        return await submit(text: text)
    }

    private var cardSubmissionID: UUID?

    var cardHost: JSONUIChatHost {
        let original = conversationID
        return { [weak self] message in
            guard message.target == .current else { throw JSONUIChatError.unavailable }
            return JSONUIChatDelivery("Current runtime conversation") { [weak self] requestID in
                guard let self, original == conversationID, latest != nil, canSend, !isStreaming,
                      queue.isEmpty else { throw JSONUIChatError.stale }
                cardSubmissionID = requestID
                guard await submit(text: message.text, id: requestID) else {
                    throw RuntimeFailure(error ?? "Message delivery was not confirmed.")
                }
            }
        }
    }

    private func submit(text: String, id: UUID = UUID()) async -> Bool {
        guard canSend, let selection, !isStreaming else { return false }
        let message = RuntimeSubmission(id: id, workspace: workspaceID, agent: selectedAgentID, parent: latest?.id,
            provider: selection.client, model: selection.model, prompt: text, taskID: taskID ?? latest?.submission.taskID,
            delegatedBy: latest?.submission.delegatedBy,
            conversationID: session.status?.allows(.conversationHistory) == true ? conversationID : nil,
            permissionMode: session.status?.allows(.permissionModes) == true
                ? latest?.submission.permissionMode ?? taskPermissionMode : nil)
        retry = message
        return await retryDelivery()
    }

    @discardableResult
    func retryDelivery() async -> Bool {
        guard hasAccess, !busy, let message = retry else { return false }
        busy = true
        revision += 1
        do {
            let response = try await session.request(.submit(message))
            guard hasAccess else { busy = false; return false }
            guard let accepted = response.runs?.first, accepted.submission == message else {
                throw URLError(.badServerResponse)
            }
            if conversationID == nil { conversationID = accepted.conversationID ?? accepted.id }
            if !timeline.contains(where: { $0.id == accepted.id }) {
                timeline.append(accepted)
                messages += accepted.projectMessages
            }
            acknowledge(message)
            offline = false
            busy = false
            return true
        } catch {
            guard hasAccess else { busy = false; return false }
            if error is RuntimeFailure {
                // A definite rejection must not be retried against a different head.
                retry = nil
                restoreQueue()
                await session.refresh()
            }
            busy = false
            if error is RuntimeFailure { await refresh() }
            guard hasAccess else { return false }
            self.error = error.localizedDescription
            MobileHaptics.connectionError()
            return false
        }
    }

    private func acknowledge(_ message: RuntimeSubmission) {
        retry = nil
        if queue.first?.id == message.id {
            queue.removeFirst()
            queuedAfter = timeline.first { $0.submission.id == message.id }?.id
        } else if message.id != cardSubmissionID {
            clearDraft(ifMatching: message.prompt)
        }
    }

    private func clearDraft(ifMatching text: String) {
        if draft.trimmingCharacters(in: .whitespacesAndNewlines) == text { draft = "" }
    }

    private func restoreQueue() {
        guard !queue.isEmpty else { return }
        draft = (queue.map(\.text) + [draft]).filter { !$0.isEmpty }.joined(separator: "\n\n")
        queue.removeAll()
        queuedAfter = nil
    }

    private func sendNextIfReady() async {
        guard let next = queue.first, retry == nil else { return }
        guard latest?.id == queuedAfter, isStreaming || latest?.phase == .completed && latest?.session != nil else {
            restoreQueue()
            error = String(localized: "The turn changed. Review the queued messages in your draft before sending.")
            return
        }
        if !isStreaming { _ = await submit(text: next.text, id: next.id) }
    }

    func removeQueued(_ id: UUID) async {
        guard retry?.id != id else { return }
        queue.removeAll { $0.id == id }
    }

    func editQueued(_ id: UUID, text: String?, interrupt: Bool) async throws {
        guard hasAccess, !interrupt, let text, retry?.id != id,
              let index = queue.firstIndex(where: { $0.id == id }) else {
            throw RuntimeFailure(String(localized: "This queued message can no longer be edited."))
        }
        queue[index] = .init(id: id, text: text)
    }

    func stop() async {
        if let latest { await stop(latest.id) }
    }

    func stop(_ expected: UUID) async {
        guard available, latest?.id == expected, isStreaming else { return }
        do { try await perform(.interrupt(expected)) }
        catch { self.error = error.localizedDescription }
    }

    func decide(_ id: String, decision: MobilePermissionDecision) async throws {
        guard available, session.status?.allows(.approvals) == true, let latest, let approval = latest.pending,
              approval.id.uuidString == id, decision != .allowAlways else {
            throw RuntimeFailure(String(localized: "This permission request is unavailable."))
        }
        try await perform(.decide(latest.id, approval: approval.id, allow: decision == .allowOnce))
    }

    private func perform(_ command: RuntimeCommand) async throws {
        revision += 1
        busy = true
        let result: Result<RuntimeReply, Error>
        do { result = .success(try await session.request(command)) } catch { result = .failure(error) }
        busy = false
        await refresh()
        _ = try result.get()
    }
}

extension RuntimeApproval {
    func mobileCard(sessionID: String, projectID: UUID?, title: String) -> PendingConfirmationPayload {
        .init(id: id.uuidString, sessionID: sessionID, projectID: projectID, title: title, message: detail,
              confirmLabel: String(localized: "Allow Once"), cancelLabel: String(localized: "Deny"),
              isDestructive: false, permission: .init(toolName: title, summary: detail, inputJSON: detail))
    }
}
