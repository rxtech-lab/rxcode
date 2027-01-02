import Foundation
import RuntimeProtocol

struct WhatsAppRun: Codable {
    let ticket: WhatsAppHost.Ticket
    let agent: UUID
    var launched = false
    var completion: Bool?
    var replyTo: String?
    var approvedReply: String?
}

extension Runtime {
    /// A single private registration per worker. The run journal deduplicates by submission ID.
    public func pollWhatsApp() async {
        guard !paused else { return }
        guard let host = whatsAppHost(), let agent = state.agents[host.agent] else { return }
        await processWhatsApp(host, agent: agent)
    }

    func whatsAppHost() -> WhatsAppHost? {
        let file = root.appendingPathComponent("whatsapp.json")
        guard let mode = try? FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber,
              mode.intValue & 0o077 == 0, let bytes = try? Data(contentsOf: file),
              var host = try? JSONDecoder().decode(WhatsAppHost.self, from: bytes),
              let serviceAdapter else { return nil }
        host.transport = { url, headers, body in
            try await Self.requestJSON(url, headers: headers, body: body, adapter: serviceAdapter)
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
                item.replyTo = message.replyTo
                item.approvedReply = message.approvedReply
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
            var success = run?.phase == .completed
            if let run, success, let to = item.replyTo, let approved = item.approvedReply {
                let result = run.events.filter { $0.kind == .text && $0.fromUser != true }.map(\.text).joined()
                if result.trimmingCharacters(in: .whitespacesAndNewlines) == "REPLY" {
                    do { try await host.reply(ticket, to: to, text: approved) }
                    catch { success = false }
                }
            }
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
