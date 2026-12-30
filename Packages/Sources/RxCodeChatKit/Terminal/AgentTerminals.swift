import RuntimeProtocol
import SwiftUI

/// The terminals that the agent of one conversation has open, on this Mac, a
/// paired Mac or a Linux server. `perform` hides the connection.
@MainActor @Observable
public final class AgentTerminals {
    public typealias Perform = @MainActor (RuntimeTerminalCommand) async throws -> RuntimeTerminalReply

    struct Presentation: Identifiable, Equatable {
        let id: UUID
        /// Whether to start with what the agent asked, rather than the live terminal.
        let asksFirst: Bool
    }

    private(set) var terminals: [RuntimeTerminal] = []
    private(set) var isLoaded = false
    var presented: Presentation?
    /// Whether the programs run on this device, where a browser reaches them directly.
    @ObservationIgnored var isLocal = false
    @ObservationIgnored var perform: Perform = { _ in RuntimeTerminalReply() }
    @ObservationIgnored private var conversation: String?
    /// A request opens by itself only once. Its card can open it again.
    @ObservationIgnored private var offered: Set<UUID> = []

    subscript(id: UUID) -> RuntimeTerminal? { terminals.first { $0.id == id } }

    func follow(_ conversation: String, isActive: Bool) async {
        if self.conversation != conversation {
            self.conversation = conversation
            terminals = []
            isLoaded = false
            presented = nil
        }
        while !Task.isCancelled {
            if let reply = try? await perform(.list(conversation: conversation)), !Task.isCancelled {
                receive(reply.terminals)
            }
            // Nothing can change once the agent and its programs have stopped.
            guard isActive || !isLoaded || terminals.contains(where: { !$0.ended }) else { return }
            try? await Task.sleep(for: .seconds(isActive ? 1 : 3))
        }
    }

    func receive(_ list: [RuntimeTerminal]) {
        if terminals != list { terminals = list }
        isLoaded = true
        guard presented == nil,
              let waiting = list.last(where: { $0.request.map { !offered.contains($0.id) } ?? false }),
              let request = waiting.request else { return }
        offered.insert(request.id)
        presented = Presentation(id: waiting.id, asksFirst: request.kind != .takeover)
    }

    func update(_ terminal: RuntimeTerminal) {
        guard let index = terminals.firstIndex(where: { $0.id == terminal.id }), terminals[index] != terminal else { return }
        terminals[index] = terminal
    }

    func open(_ id: UUID) {
        guard let terminal = self[id] else { return }
        if let request = terminal.request { offered.insert(request.id) }
        presented = Presentation(id: id, asksFirst: terminal.request.map { $0.kind != .takeover } ?? false)
    }

    /// The answer reaches the agent, which then removes the request everywhere.
    func answer(_ request: RuntimeTerminalRequest, in id: UUID, _ answer: RuntimeTerminalAnswer) async throws {
        _ = try await perform(.answer(id, request: request.id, answer))
        guard var terminal = self[id], terminal.request?.id == request.id else { return }
        terminal.request = nil
        update(terminal)
    }
}

extension EnvironmentValues {
    @Entry var agentTerminals: AgentTerminals?
}

extension View {
    /// Shows the terminals of an agent conversation: its cards open them, and
    /// a request from the agent opens by itself. Pass no conversation when the
    /// host has no terminals.
    public func agentTerminals(
        conversation: String?, isActive: Bool, isLocal: Bool = false, perform: @escaping AgentTerminals.Perform
    ) -> some View {
        modifier(AgentTerminalsModifier(
            conversation: conversation, isActive: isActive, isLocal: isLocal, perform: perform))
    }
}

private struct AgentTerminalsModifier: ViewModifier {
    struct Subject: Equatable {
        let conversation: String?
        let isActive: Bool
    }

    let conversation: String?
    let isActive: Bool
    let isLocal: Bool
    let perform: AgentTerminals.Perform
    @State private var model = AgentTerminals()

    func body(content: Content) -> some View {
        @Bindable var model = model
        content
            .environment(\.agentTerminals, conversation == nil ? nil : model)
            .task(id: Subject(conversation: conversation, isActive: isActive)) {
                guard let conversation else {
                    model.presented = nil
                    return
                }
                model.isLocal = isLocal
                model.perform = perform
                await model.follow(conversation, isActive: isActive)
            }
            .sheet(item: $model.presented) { AgentTerminalSheet(model: model, presentation: $0) }
            .sensoryFeedback(.warning, trigger: model.presented) { _, new in new?.asksFirst == true }
    }
}
