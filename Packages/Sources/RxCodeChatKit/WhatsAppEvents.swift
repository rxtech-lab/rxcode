import Foundation
import RxCodeCore
import SwiftUI
import WebKit

public struct WhatsAppEvents: View {
    let api: CloudAgentClient
    let agentID: String
    let enableHost: (() async throws -> Void)?
    @State private var show = false
    @State private var data: WhatsAppState?

    public init(api: CloudAgentClient, agentID: String, enableHost: (() async throws -> Void)? = nil) {
        self.api = api
        self.agentID = agentID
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
                WhatsAppSheet(api: api, agentID: agentID, enableHost: enableHost, data: $data)
            }
            #if os(iOS)
            .sensoryFeedback(.selection, trigger: show)
            #endif
        }
    }

    private var status: String {
        guard let data, data.state == "connected" else { return "Connect WhatsApp" }
        guard let receiver = data.agents.first(where: { $0.id == data.receiver }) else { return "Assign this agent" }
        if receiver.id == agentID || receiver.localId == agentID { return "Receiving WhatsApp events" }
        return receiver.name
    }
}

private struct WhatsAppSheet: View {
    let api: CloudAgentClient
    let agentID: String
    let enableHost: (() async throws -> Void)?
    @Binding var data: WhatsAppState?
    @Environment(\.dismiss) var dismiss
    @State private var error: String?
    @State private var busy = false
    @State private var phone = ""
    @State private var qr: Data?
    @State private var expires = Date.distantPast
    @State private var guide = false
    @State private var selected: WhatsAppState.Agent?
    @State private var confirm = false
    @State private var disconnect = false
    @State private var recipient = ""
    @State private var testID = UUID()
    @State private var confirmSend = false
    @State private var result: String?
    @State private var review: WhatsAppState.Activity?
    @State private var editing: WhatsAppState?

    var body: some View {
        NavigationStack {
            Form {
                if let d = data {
                    Section("Connection") {
                        LabeledContent("WaSenderAPI", value: d.masked ?? d.state)
                        Button("Watch setup guide") { guide = true }
                        if d.state != "connected" { pairing(d) }
                        if d.state != "disconnected" {
                            Button("Check connection") { perform { _ = try await api.whatsApp("connection/check", method: "POST") } }
                            Button("Disconnect", role: .destructive) { disconnect = true }
                        }
                    }
                    if d.state == "connected" {
                        assignment(d)
                        allowance(d)
                        Section("Activity") {
                            ForEach(d.activity) { item in
                                VStack(alignment: .leading) {
                                    if !item.reviewed && (item.state == "unknown" || (item.direction == "incoming" && ["completion_unknown","failed"].contains(item.state))) {
                                        Button(item.state == "unknown" ? "Review unknown delivery" : "Review unfinished conversation") { review = item }
                                    }
                                    Text(item.preview ?? item.direction.capitalized)
                                    Text(item.state.replacingOccurrences(of: "_", with: " ") + " · " + item.date)
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } else { Button("Load WhatsApp") { perform {} } }
            }
            .formStyle(.grouped)
            .disabled(busy)
            .navigationTitle("WhatsApp")
            .toolbar { Button("Done") { dismiss() } }
            .navigationDestination(isPresented: $guide) {
                WebKit.WebView(url: CloudAgentClient.whatsAppOrigin.appending(path: "en/whatsapp-guide"))
                    .navigationTitle("Setup guide")
            }
            .alert("WhatsApp", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK") { error = nil }
            } message: { Text(error ?? "") }
            .confirmationDialog("Check WhatsApp first. Retrying can repeat earlier actions. Reviewing a send leaves usage unchanged.", isPresented: Binding(get: { review != nil }, set: { if !$0 { review = nil } }), titleVisibility: .visible, presenting: review) { item in
                if item.state == "unknown" {
                    Button("Seen in WhatsApp") { reviewItem(item, "seen") }
                    Button("Dismiss warning") { reviewItem(item, "dismiss") }
                } else {
                    Button("Retry processing", role: .destructive) { reviewItem(item, "retry") }
                }
            }
            .confirmationDialog("Disconnect WhatsApp?", isPresented: $disconnect) {
                Button("Disconnect", role: .destructive) {
                    if let d = data { perform { _ = try await api.whatsApp("connection", method: "DELETE", body: ["version": .number(Double(d.version))]) } }
                }
            }
            .confirmationDialog("Change receiving agent?", isPresented: $confirm, titleVisibility: .visible) {
                Button("Cancel", role: .cancel) { editing = nil }
                Button(selected?.name ?? "Remove assignment") {
                    if let d = editing { save(d, agent: selected?.id) }
                }
            } message: {
                Text("\(editing?.counts.pending ?? 0) pending messages follow the receiver. Already downloaded messages cannot be recalled or automatically redelivered.")
            }
            .task {
                while !Task.isCancelled {
                    if !busy && !confirm && !confirmSend && editing == nil {
                        do { data = try await api.whatsAppState() }
                        catch { if data == nil && !Task.isCancelled { self.error = error.localizedDescription } }
                    }
                    try? await Task.sleep(for: .seconds(10))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 590)
        #else
        .sensoryFeedback(.selection, trigger: confirm)
        .sensoryFeedback(.success, trigger: result)
        .sensoryFeedback(.error, trigger: error)
        #endif
        .overlay { if busy { ProgressView("Updating…").padding().background(.regularMaterial, in: .rect(cornerRadius: 16)) } }
    }

    @ViewBuilder func pairing(_ d: WhatsAppState) -> some View {
        if !d.configured {
            Text("Enable this test account in Flowcy using account ID \(d.owner).").textSelection(.enabled)
        } else if d.state == "pairing" {
            if let qr, expires > .now {
                #if os(macOS)
                if let image = NSImage(data: qr) { Image(nsImage: image).resizable().frame(width: 220, height: 220) }
                #else
                if let image = UIImage(data: qr) { Image(uiImage: image).resizable().frame(width: 220, height: 220) }
                #endif
            }
            Button("Refresh QR code") { perform { try await loadQR(refresh: true) } }
            Text("Scan in Linked Devices on your phone, then check the connection.")
        } else {
            Text("WaSenderAPI uses a linked device and can read messages. Use a test number.")
            if !d.linked { TextField("Phone with country code", text: $phone) }
            if d.state == "expired" { Text("Disconnect this expired session before reconnecting.") }
            else { Button("Connect WhatsApp") { perform { try await loadQR(refresh: false) } } }
        }
    }

    func loadQR(refresh: Bool) async throws {
        struct Pair: Decodable { let qr: String?; let expiresAt: Double? }
        let bytes = try await api.whatsApp(refresh ? "connection/pairing" : "connection", method: refresh ? "GET" : "POST", body: ["phone": .string(phone)])
        let code = try JSONDecoder().decode(Pair.self, from: bytes)
        qr = code.qr.flatMap { Data(base64Encoded: String($0.split(separator: ",").last ?? "")) }
        expires = Date(timeIntervalSince1970: (code.expiresAt ?? 0) / 1000)
    }

    func assignment(_ d: WhatsAppState) -> some View {
        Section("Receiving agent") {
            ForEach(d.agents) { agent in
                Button {
                    selected = agent
                    editing = d
                    confirm = true
                } label: {
                    HStack {
                        Label(agent.name, systemImage: agent.kind == "cloud" ? "cloud" : "desktopcomputer")
                        Spacer()
                        Text(agent.online ? "Online" : "Offline").font(.caption).foregroundStyle(.secondary)
                        if agent.id == d.receiver { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                    }
                }
            }
            if let enableHost { Button("Register this Mac") { perform { try await enableHost() } } }
            if d.receiver != nil {
                Button("Remove assignment", role: .destructive) { selected = nil; editing = d; confirm = true }
            }
            if let current = d.agents.first(where: { $0.id == d.receiver }), !current.online {
                Text("Receiver offline. Messages wait until it reconnects or you switch agents.").foregroundStyle(.orange)
            }
            Text("\(d.counts.pending) pending · \(d.counts.processing) processing")
            NavigationLink("Conversations") {
                ConversationOptions(draft: d) { save($0, agent: $0.receiver) }
            }
        }
    }

    func allowance(_ d: WhatsAppState) -> some View {
        Section("Shared outgoing allowance") {
            if d.usage.status == "unavailable" { Text("Billing unavailable. Incoming messages remain active.") }
            else {
                Text(d.usage.remaining.map { "\($0) remaining" } ?? "Unlimited")
                Text("\(d.usage.confirmed ?? 0) confirmed · \(d.usage.held ?? 0) awaiting confirmation")
                if let reset = d.usage.resetsAt { Text("Resets \(reset)").font(.caption) }
                if d.usage.remaining == 0 || !d.sending { Text("Sending paused. Incoming messages remain active.") }
            }
            Text("Send a message from another phone and check Activity. No outgoing unit is needed.")
            TextField("Test recipient", text: $recipient)
            Button("Send test message") { confirmSend = true }
                .disabled(recipient.isEmpty || d.receiver == nil || !d.sending || d.usage.status != "available" || !d.capabilities.contains("text"))
                .confirmationDialog("Use one outgoing unit? A second send may duplicate a previous test.", isPresented: $confirmSend, titleVisibility: .visible) {
                    Button("Send") { perform {
                        let bytes = try await api.whatsApp("messages", method: "POST", body: [
                            "requestId": .string(testID.uuidString), "agent": .string(d.receiver ?? ""),
                            "message": .object(["kind": .string("text"), "text": .string("Flowcy WhatsApp connection test"), "to": .string(recipient)])
                        ])
                        struct Sent: Decodable { let state: String }
                        result = try JSONDecoder().decode(Sent.self, from: bytes).state
                        testID = UUID()
                    }}
                }
        }
        .overlay { if let result { Button("Test · " + result) { self.result = nil }.padding().background(.regularMaterial, in: Capsule()) } }
    }

    func reviewItem(_ item: WhatsAppState.Activity, _ action: String) {
        perform { _ = try await api.whatsApp("review", method: "POST", body: ["reference": .string(item.id), "action": .string(action)]) }
    }

    func save(_ d: WhatsAppState, agent: String?) {
        perform {
            let settings = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(d.settings))
            _ = try await api.whatsApp("assignment", method: "PUT", body: [
                "agent": agent.map(JSONValue.string) ?? .null, "version": .number(Double(d.version)), "settings": settings
            ])
        }
    }

    func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false; editing = nil }
            do { try await operation(); data = try await api.whatsAppState() }
            catch { self.error = error.localizedDescription }
        }
    }
}

private struct ConversationOptions: View {
    @State var draft: WhatsAppState
    let save: (WhatsAppState) -> Void
    @Environment(\.dismiss) var dismiss
    var body: some View {
        Form {
            Toggle("Direct messages", isOn: $draft.settings.direct)
            Picker("Groups", selection: $draft.settings.groups) {
                Text("Off").tag("off")
                Text("All").tag("all")
                Text("Selected").tag("selected")
            }
            if draft.settings.groups == "selected" {
                TextField("Group IDs, separated by commas", text: Binding(
                    get: { draft.settings.selected.joined(separator: ",") },
                    set: { draft.settings.selected = $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }))
            }
            Toggle("Group mentions", isOn: $draft.settings.mentions)
            Toggle("Replies to this account", isOn: $draft.settings.replies)
            Toggle("Automatic replies", isOn: $draft.settings.autoReply)
            if draft.settings.autoReply {
                TextField("Approved reply for Mac and Linux", text: $draft.settings.hostReply, axis: .vertical)
                Text("Leave empty to keep Mac and Linux silent. Cloud agents may draft replies. Accepted replies use one outgoing unit.").font(.caption)
            }
            Toggle("Show message previews", isOn: $draft.settings.previews)
            TextField("Event instructions", text: $draft.settings.instructions, axis: .vertical)
        }
        .formStyle(.grouped)
        .navigationTitle("Conversations")
        .toolbar { Button("Save") { save(draft); dismiss() } }
    }
}
