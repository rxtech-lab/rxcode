import RuntimeProtocol
import SwiftUI

extension RuntimeDirectory {
    /// Update a single field. Older runtimes only support replacing the full profile,
    /// so read it again first and preserve independent edits and local avatar choices.
    func saveMemory(_ memory: String?, for agent: RuntimeAgent, on machine: ExecutionMachine,
                    request: RuntimeAgentRequest) async throws -> RuntimeAgent {
        guard let status = statuses[machine.id], AgentPage.memory.isAvailable(on: status) else {
            throw RuntimeFailure("This device cannot edit memory on this runtime.")
        }
        if status.allows(.agentMemory) {
            let reply = try await request(.saveAgentMemory(agent.id, memory: memory, expected: agent.memory))
            guard let updated = reply.agents?.first(where: { $0.id == agent.id }), updated.memory == memory else {
                throw RuntimeFailure("Memory update was not confirmed. Refresh to check the saved text.")
            }
            return updated
        }
        guard var latest = try await request(.agents).agents?.first(where: { $0.id == agent.id }) else {
            throw RuntimeFailure("This agent is no longer available.")
        }
        guard latest.memory == agent.memory else {
            throw RuntimeFailure("Memory changed on another device. Reload before saving.")
        }
        if !status.supports(.agentAvatars) {
            latest.petLookId = agents[machine.id]?.first(where: { $0.id == agent.id })?.petLookId
        }
        latest.memory = memory
        _ = try await request(.saveAgent(latest))
        return latest
    }
}

struct RuntimeMemoryEditor: View {
    @Environment(\.dismiss) private var dismiss
    let agent: RuntimeAgent
    let machine: ExecutionMachine
    let directory: RuntimeDirectory
    let request: RuntimeAgentRequest
    let saved: (RuntimeAgent) -> Void
    @State private var text: String
    @State private var confirmingClear = false
    @State private var busy = false
    @State private var error: String?

    init(agent: RuntimeAgent, machine: ExecutionMachine, directory: RuntimeDirectory,
         request: @escaping RuntimeAgentRequest, saved: @escaping (RuntimeAgent) -> Void) {
        self.agent = agent
        self.machine = machine
        self.directory = directory
        self.request = request
        self.saved = saved
        _text = State(initialValue: agent.memory ?? "")
    }

    private var memory: String? {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $text)
                        .frame(minHeight: 210)
                        .accessibilityLabel("Facts and preferences")
                } header: {
                    Text("Facts and preferences")
                } footer: {
                    Text("\(agent.name) uses this memory in chats and scheduled tasks on \(machine.name).")
                }
                if agent.memory?.isEmpty == false {
                    Button("Clear Memory…", role: .destructive) { confirmingClear = true }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(agent.memory?.isEmpty == false ? "Edit Memory" : "Add Memory")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save(memory) }.disabled(memory == nil || memory == agent.memory)
                }
            }
            .confirmationDialog("Clear this agent’s memory?", isPresented: $confirmingClear, titleVisibility: .visible) {
                Button("Clear Memory", role: .destructive) { save(nil) }
                Button("Cancel", role: .cancel) {}
            }
        }
        .runtimeOperation(busy: busy, error: $error)
        .runtimeSize()
    }

    private func save(_ value: String?) {
        busy = true
        Task {
            defer { busy = false }
            do {
                saved(try await directory.saveMemory(value, for: agent, on: machine, request: request))
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
