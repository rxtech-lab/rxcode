import Foundation
import RuntimeProtocol

struct WhatsAppRun: Codable {
    let ticket: WhatsAppHost.Ticket
    let agent: UUID
    var launched = false
    var completion: Bool?
    /// Missing when nobody expects an answer.
    var chat: WhatsAppHost.Message.Chat?
}

extension Runtime {
    private var pendingHost: URL { root.appendingPathComponent("whatsapp.pending") }
    private var activeHost: URL { root.appendingPathComponent("whatsapp.json") }

    /// Only the digest goes back over the paired connection. The key stays outside agent workspaces.
    func prepareWhatsApp(_ id: UUID) throws -> String {
        guard serviceAdapter != nil else { throw RuntimeFailure("WhatsApp service unavailable") }
        guard let agent = state.agents[id] else { throw RuntimeFailure("Unknown agent") }
        guard ChatOnly.supports(agent.provider) else { throw RuntimeFailure(ChatOnly.unsupported) }
        let key = UUID().uuidString + UUID().uuidString
        let data = try JSONEncoder().encode(WhatsAppHost(agent: id, key: key))
        let temporary = root.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw RuntimeFailure("Cannot save WhatsApp registration")
        }
        guard rename(temporary.path, pendingHost.path) == 0 else { throw RuntimeFailure("Cannot save WhatsApp registration") }
        return Data(key.utf8).runtimeDigest
    }

    /// A lost relay reply or failed web assignment must leave the old worker registration intact.
    func activateWhatsApp(check: @Sendable (WhatsAppHost) async throws -> Bool) async {
        guard let host = readHost(pendingHost) else { return }
        let selected: Bool
        do {
            selected = try await check(host)
        } catch WhatsAppHost.Failure.stale {
            selected = false
        } catch {
            // Retry when the server becomes reachable again.
            return
        }
        // Another click can replace the pending key while the status request is in flight.
        guard !paused, readHost(pendingHost)?.sameRegistration(as: host) == true else { return }
        if selected, state.agents[host.agent] != nil {
            if rename(pendingHost.path, activeHost.path) == 0 { reportedWhatsAppTools = nil }
        } else if let date = try? pendingHost.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  date.timeIntervalSinceNow < -300 {
            // A poll may arrive before registration, or between registration and assignment.
            try? FileManager.default.removeItem(at: pendingHost)
        }
    }

    /// A single private registration per worker. The run journal deduplicates by submission ID.
    public func pollWhatsApp() async {
        guard !paused else { return }
        await activateWhatsApp { try await $0.isReceiver() }
        guard !paused, let host = whatsAppHost(), let agent = state.agents[host.agent] else { return }
        await reportWhatsAppTools(host, agent: agent)
        await processWhatsApp(host, agent: agent)
    }

    /// The WhatsApp turn of a submission. Other people can write to it, so it gets only the allowed servers.
    func whatsAppRun(_ submission: RuntimeSubmission) -> WhatsAppRun? {
        state.whatsApp.flatMap { $0.ticket.claim == submission.id ? $0 : nil }
    }

    /// Runs a command or opens a file for a WhatsApp turn. The owner's own chat works where the agent works: in its
    /// container, or on this computer if Job Isolation is off. A group gets a new, empty container, or nothing.
    func callComputer(_ tool: String, arguments: Data, id: UUID, device: String?) async throws -> String {
        guard !paused, let run = runs[id], run.phase.active, let process = processes[id],
              let chat = whatsAppRun(run.submission)?.chat else { throw RuntimeFailure("This turn ended.") }
        try authorize(.submit(run.submission), device: device)
        let computer: ChatComputer
        if let open = chatComputers[id] {
            computer = open
        } else {
            let own: ChatComputer.Place = process.container.map { .container($0.name, docker: $0.engine.docker) }
                ?? .computer(in: process.directory)
            computer = ChatComputer(tools: chat.computerTools) { [self] in
                chat.group ? try await groupBox(id) : own
            }
            chatComputers[id] = computer
        }
        let fields = (try? JSONDecoder().decode([String: String].self, from: arguments)) ?? [:]
        do { return try await computer.call(tool, fields) } catch let error as ChatComputer.Failure {
            throw RuntimeFailure(error.message)
        }
    }

    private func groupBox(_ id: UUID) async throws -> ChatComputer.Place {
        guard let engine = try? await engine() else { throw ChatComputer.Failure(ChatComputer.noContainer) }
        try Task.checkCancellation()
        return try await ChatComputer.Box.docker(
            engine.docker, image: engine.image, user: engine.user, name: "rxcode-chat-" + id.uuidString.lowercased(),
            label: Container.label + "=" + identity.id).open()
    }

    /// Names only. Addresses and credentials stay on this runtime.
    private func reportWhatsAppTools(_ host: WhatsAppHost, agent: RuntimeAgent) async {
        let tools = activeServers(for: agent.provider).map {
            WhatsAppHost.Tool(id: $0.id.uuidString.lowercased(), name: $0.name)
        }
        guard reportedWhatsAppTools?.agent != agent.id || reportedWhatsAppTools?.tools != tools else { return }
        do {
            try await host.report(tools)
            reportedWhatsAppTools = (agent.id, tools)
        } catch {
            // Reported again on the next poll.
        }
    }

    /// The agent's last words, without what it said while working. `nil` if it did anything besides talking
    /// and using the allowed servers: then the answer may contain something it should never have read.
    static func whatsAppAnswer(_ run: RuntimeRun) -> String? {
        let events = run.events
        guard events.compactMap(\.tool).allSatisfy({ ChatOnly.permits($0.name) }) else { return nil }
        let start = events.lastIndex { $0.kind == .tool }.map { $0 + 1 } ?? 0
        return events[start...].filter { $0.kind == .text && $0.fromUser != true }.map(\.text).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func whatsAppHost() -> WhatsAppHost? {
        readHost(activeHost)
    }

    private func readHost(_ file: URL) -> WhatsAppHost? {
        guard let mode = try? FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber,
              mode.intValue & 0o077 == 0, let bytes = try? Data(contentsOf: file),
              var host = try? JSONDecoder().decode(WhatsAppHost.self, from: bytes),
              let serviceAdapter else { return nil }
        host.historyRoot = root.appendingPathComponent("whatsapp-history")
        host.transport = { url, method, headers, body in
            try await Self.requestJSON(url, method: method, headers: headers, body: body, adapter: serviceAdapter)
        }
        return host
    }

    private func processWhatsApp(_ host: WhatsAppHost, agent: RuntimeAgent) async {
        do {
            // A new registration must not be blocked by the previous host's
            // journal. Flowcy retains the old claim for the owner to review.
            if let previous = state.whatsApp, previous.agent != agent.id {
                try clearWhatsApp()
            }
            if state.whatsApp == nil {
                guard !runs.values.contains(where: { $0.submission.agent == agent.id && $0.phase.active }),
                      let ticket = try await host.pending() else { return }
                var next = state
                next.whatsApp = WhatsAppRun(ticket: ticket, agent: agent.id)
                try commit(next)
            }
            guard var item = state.whatsApp, item.agent == agent.id else { return }
            let ticket = item.ticket
            if let success = item.completion {
                try await host.finish(ticket, success: success)
                try clearWhatsApp()
                return
            }
            if !item.launched {
                let message = try await host.claim(ticket)
                item.chat = message.chat
                try await host.processing(ticket)
                var next = state
                item.launched = true
                next.whatsApp = item
                try commit(next)
                guard state.agents[agent.id] != nil, !paused else { return }
                _ = try submit(.init(id: ticket.claim, agent: agent.id, provider: agent.provider,
                                     model: agent.model, prompt: message.prompt, permissionMode: .ask), device: nil)
            }
            let run = runs.values.first { $0.submission.id == ticket.claim }
            if run?.phase.active == true {
                try await host.processing(ticket)
                return
            }
            let text = run.flatMap { $0.phase == .completed ? Self.whatsAppAnswer($0) : nil }
            if item.chat != nil, let text {
                // The server completes the event with the answer. A lost response is repeated on the
                // next poll, which doesn't send twice.
                try await host.answer(ticket, text: text)
                try clearWhatsApp()
                return
            }
            let success = text != nil
            // Once the outcome is known, a lost acknowledgement must only
            // retry the acknowledgement, even across a process restart.
            item.completion = success
            var next = state
            next.whatsApp = item
            try commit(next)
            try await host.finish(ticket, success: success)
            try clearWhatsApp()
        } catch WhatsAppHost.Failure.stale {
            try? clearWhatsApp()
        } catch {
            // The durable ticket is retried on the next poll.
        }
    }

    private func clearWhatsApp() throws {
        var next = state
        next.whatsApp = nil
        try commit(next)
    }
}
