import RxCodeCore
import SwiftUI

/// One row per agent. Who it talks to, its groups and its tools are set on the web, in the same place for every agent.
public struct WhatsAppEvents: View {
    let api: CloudAgentClient
    let agentID: String
    let agentName: String
    let canAnswer: Bool
    let enableHost: (() async throws -> Void)?
    @State private var show = false
    @State private var data: WhatsAppState?

    /// - Parameter canAnswer: False when the agent's model runs its own tools, which can't be kept out of a chat with others.
    /// - Parameter enableHost: Registers this Mac for the agent. Missing where the agent runs elsewhere.
    public init(api: CloudAgentClient, agentID: String, agentName: String, canAnswer: Bool = true,
                enableHost: (() async throws -> Void)? = nil) {
        self.api = api
        self.agentID = agentID
        self.agentName = agentName
        self.canAnswer = canAnswer
        self.enableHost = enableHost
    }

    public var body: some View {
        Section {
            Button { show = true } label: {
                HStack {
                    Label("WhatsApp", systemImage: "message.fill").foregroundStyle(.green)
                    Spacer()
                    Text(status).foregroundStyle(.secondary).font(.footnote)
                    Image(systemName: "chevron.right").font(.caption)
                }
            }
            .task { data = try? await api.whatsAppState() }
            .sheet(isPresented: $show) {
                WhatsAppSheet(api: api, agentID: agentID, name: agentName, canAnswer: canAnswer, enableHost: enableHost, data: $data)
            }
            #if os(iOS)
            .sensoryFeedback(.selection, trigger: show)
            #endif
        }
    }

    private var status: String {
        guard let data else { return "" }
        if data.answers(agentID) { return "Answers on WhatsApp" }
        return data.agents.first { $0.id == data.receiver }.map { "\($0.name) answers" } ?? "Off"
    }
}

struct WhatsAppSheet: View {
    let api: CloudAgentClient
    let agentID: String
    let name: String
    let canAnswer: Bool
    let enableHost: (() async throws -> Void)?
    @Binding var data: WhatsAppState?
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var busy = false
    @State private var confirm = false
    @State private var changes = 0

    private var current: WhatsAppState.Agent? { data?.agents.first { $0.id == data?.receiver } }
    private var isOn: Bool { data?.answers(agentID) == true }

    var body: some View {
        NavigationStack {
            Form {
                if let data {
                    if data.configured {
                        Section { summary(data) }
                        Section {
                            if isOn {
                                Button("Stop answering", role: .destructive) { confirm = true }
                            } else {
                                Button("Let \(name) answer") { if current == nil { assign(true) } else { confirm = true } }
                                    .disabled(!canAnswer)
                            }
                            if isOn, let url = data.chatUrl.flatMap(URL.init(string:)) {
                                Link(data.person == nil ? "Say hi on WhatsApp" : "Open the chat", destination: url)
                            }
                            Link("Groups, tools and permissions", destination: settings)
                        } footer: {
                            Text("\(name) uses only the tools, commands and files you allow there. In groups, commands run in a separate container.")
                        }
                    } else {
                        ContentUnavailableView("WhatsApp isn't available yet", systemImage: "message",
                                               description: Text("Flowcy hasn't turned it on for this account."))
                    }
                } else if error == nil {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            .formStyle(.grouped)
            .disabled(busy)
            .navigationTitle("WhatsApp")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .alert("WhatsApp", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) { error = nil }
            } message: { Text(error ?? "") }
            .confirmationDialog(isOn ? "Stop answering on WhatsApp?" : "Let \(name) answer instead of \(current?.name ?? "")?",
                                isPresented: $confirm, titleVisibility: .visible) {
                Button(isOn ? "Stop answering" : "Let \(name) answer", role: isOn ? .destructive : nil) { assign(!isOn) }
            } message: {
                Text(isOn ? "New messages wait until you choose an agent." : "One agent answers at a time. Waiting messages go to \(name).")
            }
            .task {
                while !Task.isCancelled {
                    if !busy, !confirm {
                        do { data = try await api.whatsAppState() } catch {
                            if data == nil, !Task.isCancelled { self.error = error.localizedDescription }
                        }
                    }
                    try? await Task.sleep(for: .seconds(10))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 440)
        #else
        .sensoryFeedback(.selection, trigger: confirm)
        .sensoryFeedback(.success, trigger: changes)
        .sensoryFeedback(.error, trigger: error) { $1 != nil }
        #endif
        .overlay {
            if busy { ProgressView("Updating…").padding().background(.regularMaterial, in: .rect(cornerRadius: 16)) }
        }
    }

    private var settings: URL { CloudAgentClient.whatsAppOrigin.appending(path: "dashboard/integrations/whatsapp") }

    @ViewBuilder private func summary(_ data: WhatsAppState) -> some View {
        VStack(spacing: 8) {
            Image(systemName: isOn ? "message.badge.filled.fill" : "message.fill")
                .font(.system(size: 44)).foregroundStyle(isOn ? .green : .secondary)
            Text(headline(data)).font(.title3.bold())
            Text(detail(data)).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
    }

    private func headline(_ data: WhatsAppState) -> String {
        if !canAnswer { return "\(name) can't answer on WhatsApp" }
        if isOn { return data.person == nil ? "Almost there" : "\(name) is answering" }
        return current.map { "\($0.name) is answering" } ?? "Nobody is answering"
    }

    private func detail(_ data: WhatsAppState) -> String {
        if !canAnswer { return "Its model runs its own tools. Choose a Claude, Codex or Flowcy model first." }
        guard isOn else { return "Chat with \(name) from your phone, or add it to a group." }
        guard let person = data.person else { return "Say hi on WhatsApp, then open the link you get to sign in." }
        if current?.online == false { return "Messages wait until Flowcy is open on that computer." }
        return "Signed in as \(person.name ?? person.masked)."
    }

    private func assign(_ on: Bool) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                var state = try await api.whatsAppState()
                if on {
                    if state.version == 0 { _ = try await api.whatsApp("connection", method: "POST") }
                    try await enableHost?()
                    state = try await api.whatsAppState()
                }
                let agent = state.agents.first { $0.id == agentID || $0.localId == agentID }
                if on, agent == nil {
                    error = "Open Flowcy on the computer where \(name) runs, then try again."
                    return
                }
                _ = try await api.whatsApp("assignment", method: "PUT", body: [
                    "agent": on ? .string(agent?.id ?? "") : .null, "version": .number(Double(state.version)),
                ])
                data = try await api.whatsAppState()
                changes += 1
            } catch { self.error = error.localizedDescription }
        }
    }
}
