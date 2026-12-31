import RuntimeProtocol
import RxAgentManagement
import RxCodeCore
import SwiftUI

extension RuntimeChat {
    var current: RuntimeRun? { timeline.last }
    var activeTurn: RuntimeRun? { timeline.first { $0.phase.active } }
    var status: RuntimeStatus? { directory.statuses[machine.id] }
    var personalAgent: RuntimeAgent? {
        requestScope == .agentChat ? agent : nil
    }

    var requestScope: RuntimeRequestScope {
        guard workspace == nil, initial?.submission.workspace == nil,
              agent != nil || initial?.submission.agent != nil else { return .standard }
        return .agentChat
    }

    func chatRequest(_ command: RuntimeCommand) async throws -> RuntimeReply {
        if let request { return try await request(command, machine) }
        return try await directory.request(command, on: machine, scope: requestScope)
    }

    var canStart: Bool {
        initialized && directoryContact?.canChat != false && !busy && !offline && activeTurn == nil && submitting == nil
            && initial?.submission.delegatedBy == nil
    }

    /// A saved model belongs to the next message. Earlier turns retain the model
    /// they actually used, including when the new choice is the client's default.
    private var nextModel: RemoteAgentSelection {
        if let personalAgent, current == nil || current?.isPersonalAgentMessage == true {
            let profile = directory.agents[machine.id]?.first { $0.id == personalAgent.id } ?? personalAgent
            return .init(machineID: machine.id, client: profile.provider, model: profile.model)
        }
        return .init(machineID: machine.id, client: provider, model: model.isEmpty ? nil : model)
    }

    var requiresClientUpdate: Bool {
        guard let current, current.isPersonalAgentMessage, current.submission.provider != nextModel.client else {
            return false
        }
        return status?.allows(.agentModelSwitching) != true
    }

    private var canRecoverInPlace: Bool {
        guard let current, current.needsAgentChatRecovery, status?.allows(.conversationHistory) == true else { return false }
        return status?.allows(.agentChatRecovery) == true
            || (status?.allows(.agentModelSwitching) == true && current.canRetryPersonalLaunch(model: nextModel.model))
    }

    /// Older hosts reject a parent with no provider session. Leave the original
    /// conversation in Activity until the host accepts the new message.
    var needsFreshChat: Bool {
        guard let personalAgent, let current, current.isPersonalAgentMessage, !current.isVoiceCall,
              current.submission.agent == personalAgent.id, current.submission.provider == nextModel.client,
              activeTurn == nil else { return false }
        return current.session?.isEmpty != false && !canRecoverInPlace
    }

    var canSubmit: Bool {
        if initial?.submission.delegatedBy != nil {
            guard status?.allows(.subagents) == true, let current, current.session != nil,
                  let agent, agent.id == current.submission.agent,
                  workspace?.id == current.submission.workspace else { return false }
        }
        let choice = nextModel
        guard initialized, directoryContact?.canChat != false, !busy, !offline, !requiresClientUpdate,
              status?.allows(.conversations) == true, status?.installed.contains(choice.client) == true else { return false }
        guard let current else { return true }
        if activeTurn != nil {
            return current.isPersonalAgentMessage && current.phase.active && current.conversationID != nil
                && choice.client == current.submission.provider
                && (choice.model == current.submission.model || status?.allows(.agentModelSwitching) == true)
                && status?.allows(.conversationHistory) == true && status?.allows(.agentFollowUps) == true
        }
        return current.session?.isEmpty == false || current.isVoiceCall || needsFreshChat || canRecoverInPlace
            || (current.isPersonalAgentMessage && choice.client != current.submission.provider)
    }

    func followConversation() async {
        guard await prepareConversation() else { return }
        var loaded = directoryContact != nil || requestScope == .agentChat
        while !Task.isCancelled {
            if loaded || current == nil {
                try? await Task.sleep(for: .seconds(activeTurn == nil ? 3 : 1))
            }
            guard !Task.isCancelled, let turn = current else { continue }
            loaded = await refresh(turn, incremental: loaded)
            if !loaded { try? await Task.sleep(for: .seconds(1)) }
        }
    }

    /// Keep the same transcript and draft mounted as a cached contact comes online.
    private func prepareConversation() async -> Bool {
        if let contact = directoryContact {
            if contact.status?.allows(.conversations) == false {
                timeline = []
                cachedTimeline = []
                submitting = nil
                initialized = false
                return false
            }
            if !contact.canChat {
                if !timeline.isEmpty { cachedTimeline = timeline }
                timeline = []
                initialized = false
            }
            if !initialized, !startingNewConversation, cachedTimeline.isEmpty {
                let saved = await directory.agentHistory.load(machine: machine.id, agent: contact.agent)
                guard !Task.isCancelled else { return false }
                cachedTimeline = saved
                loadedPersonalCache = true
            }
            guard contact.canChat else { return false }
        }
        if request == nil, requestScope == .agentChat, machine.relay == nil {
            connectionFailure = RuntimeRequestScope.missingRelay.message
            initialized = false
            return false
        }
        guard !initialized else { return true }
        connectionFailure = nil
        if startingNewConversation {
            // Reconnecting must not send the new draft to the last conversation.
            offline = false
        } else if let contact = directoryContact {
            do {
                let paged = contact.status?.allows(.conversationHistory) == true
                let snapshot = try await RuntimeHistory().refreshed(paged: paged, request: chatRequest)
                try Task.checkCancellation()
                let history = try await snapshot.personalHistory(for: contact.agent, cached: cachedTimeline,
                                                                paged: paged, request: chatRequest)
                guard !Task.isCancelled, status?.allows(.conversations) == true else { return false }
                timeline = history
                cachedTimeline = []
                offline = false
                if let latest = history.last {
                    directory.markRead(latest, on: machine.id)
                    savePersonalHistory()
                    if let submitting, history.contains(where: { $0.submission == submitting }) { self.submitting = nil }
                } else {
                    directory.agentHistory.remove(machine: machine.id, agent: contact.agent.id)
                }
            } catch {
                if !Task.isCancelled { connectionFailure = error.localizedDescription }
                return false
            }
        } else if let initial, requestScope == .agentChat {
            // A workspace summary can come from a direct connection. Use it
            // only as a reference and retrieve the actual chat over the relay.
            do {
                let history = try await RuntimeHistory.history(for: initial.conversationID ?? initial.id,
                    updating: [], paged: status?.allows(.conversationHistory) == true, request: chatRequest)
                try Task.checkCancellation()
                guard status?.allows(.conversations) == true else { return false }
                timeline = history
            } catch {
                if !Task.isCancelled { connectionFailure = error.localizedDescription }
                return false
            }
        } else if let initial {
            timeline = [initial]
        }
        provider = current?.submission.provider ?? agent?.provider ?? status?.installed.first ?? .codex
        model = current?.submission.model ?? agent?.model ?? ""
        if let task, timeline.isEmpty, draft.isEmpty {
            draft = [task.title, task.details].filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
        initialized = true
        return true
    }

    func savePersonalHistory() {
        guard let contact = directoryContact, status?.allows(.conversations) == true,
              directory.agents[machine.id]?.contains(where: { $0.id == contact.agent.id }) == true else { return }
        directory.agentHistory.save(timeline, machine: machine.id, agent: contact.agent)
    }

    private func refresh(_ turn: RuntimeRun, incremental: Bool) async -> Bool {
        do {
            let history = try await RuntimeHistory.history(for: turn.conversationID ?? turn.id,
                updating: incremental ? timeline : [], paged: status?.allows(.conversationHistory) == true,
                request: chatRequest)
            guard !Task.isCancelled, current?.id == turn.id,
                  status?.allows(.conversations) == true, let latest = history.last else { return false }
            let changed = history.count != timeline.count || zip(history, timeline).contains { fresh, old in
                fresh.id != old.id || fresh.phase != old.phase || fresh.agentReadAt != old.agentReadAt
                    || fresh.events.last?.id != old.events.last?.id
            }
            timeline = history
            if changed { savePersonalHistory() }
            if latest.id != turn.id {
                provider = latest.submission.provider
                model = latest.submission.model ?? ""
            }
            if let submitting, history.contains(where: { $0.submission == submitting }) {
                self.submitting = nil
                if draft == submitting.prompt { draft = "" }
            }
            offline = false
            directory.markRead(latest, on: machine.id)
            return true
        } catch {
            if !Task.isCancelled {
                offline = true
                if status?.allows(.conversations) != true {
                    personalChatID = UUID()
                    draft = ""
                    timeline = []
                    cachedTimeline = []
                    submitting = nil
                }
            }
            return incremental
        }
    }

    func send(_ text: String, id: UUID = UUID()) async -> Bool {
        guard canSubmit, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        // A retry must keep the original submission ID and prompt together.
        if let submitting, submitting.prompt != text { return false }
        let previousID = current?.id
        let parent = needsFreshChat ? nil : current
        let choice = nextModel
        var message = submitting ?? RuntimeSubmission(
            id: id, workspace: workspace?.id, agent: actingAgent?.id, parent: parent?.id,
            provider: choice.client, model: choice.model, prompt: text,
            taskID: task?.id ?? parent?.submission.taskID, delegatedBy: parent?.submission.delegatedBy,
            conversationID: status?.allows(.conversationHistory) == true ? parent?.conversationID : nil,
            permissionMode: status?.allows(.permissionModes) == true
                ? current?.submission.permissionMode ?? task?.agent.permissionMode?.runtimeOverride : nil)
        if submitting == nil, personalAgent != nil, status?.allows(.agentTools) == true {
            message.agentTools = true
        }
        submitting = message
        sendingAt = .now
        busy = true
        defer {
            sendingAt = nil
            busy = false
        }
        do {
            let response = try await chatRequest(.submit(message))
            guard let turn = response.runs?.first, turn.submission == message else {
                // Keep the original ID for retries when delivery is ambiguous.
                throw URLError(.badServerResponse)
            }
            guard status?.allows(.conversations) == true, initialized else { return false }
            startingNewConversation = false
            if !timeline.contains(where: { $0.id == turn.id }) {
                // Leave the old transcript and draft recoverable until the host accepts the new chat.
                if message.parent == nil, current?.id == previousID, needsFreshChat {
                    timeline = []
                }
                guard current?.id == message.parent else { throw URLError(.badServerResponse) }
                timeline.append(turn)
                savePersonalHistory()
            }
            submitting = nil
            return true
        } catch {
            // The history poll may already have confirmed this exact delivery.
            if timeline.contains(where: { $0.submission == message }) { return true }
            if error is RuntimeFailure {
                submitting = nil
                if let current { _ = await refresh(current, incremental: false) }
            }
            errorMessage = error.localizedDescription
            return false
        }
    }
}
