import RuntimeProtocol
import RxCodeCore
import SwiftUI

/// A runtime publishes native views. Code stays inert until the user adds the
/// definition to the Mac's app library and separately approves it there.
public nonisolated struct RuntimeAgentApp: Identifiable, Sendable {
    public let id: UUID
    public let title: String
    public let spec: JSONUISpec
    public let code: AgentAppCode?
    public let definition: [String: JSONValue]

    public init(_ definition: [String: JSONValue]) throws {
        let view = try JSONUITool.validated(.object(definition))
        guard view.payload.presentation == .miniApp, let title = view.payload.title, title.count <= 120,
              let app = definition["app"], let raw = app["id"]?.stringValue, let id = UUID(uuidString: raw),
              try JSONEncoder().encode(definition).count <= 65_536 else { throw AgentAppError.invalid }
        self.id = id
        self.title = title
        self.spec = view.spec
        self.definition = definition
        self.code = app["source"] == nil ? nil : try AgentAppCode(json: app)
    }

    static func catalog(_ data: Data?) throws -> [Self] {
        guard let data else { return [] }
        let definitions = try JSONDecoder().decode([[String: JSONValue]].self, from: data)
        guard definitions.count <= 32 else { throw AgentAppError.invalid }
        let apps = try definitions.map(Self.init)
        guard Set(apps.map(\.id)).count == apps.count else { throw AgentAppError.invalid }
        return apps
    }
}

extension RemoteAgentContact {
    @MainActor func publishedApps() async throws -> [RuntimeAgentApp] {
        guard canChat, status?.allows(.agentApps) == true else {
            throw RuntimeFailure("Check your conversation access and update this runtime to load its apps.")
        }
        let data = try await RemoteAgents.request(.agentApps(agent.id), on: machineID).data
        return try await Task.detached(priority: .userInitiated) { try RuntimeAgentApp.catalog(data) }.value
    }
}

struct RuntimeAppPreview: View {
    @Environment(\.dismiss) private var dismiss
    let app: RuntimeAgentApp
    let add: ((RuntimeAgentApp) async throws -> Void)?
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if app.code != nil {
                        if let add {
                            Text("Add this app to your Mac to review its code. It runs only after approval.")
                                .foregroundStyle(.secondary)
                            Button("Add to Mac for Review", systemImage: "desktopcomputer") {
                                busy = true
                                Task {
                                    defer { busy = false }
                                    do {
                                        try await add(app)
                                        dismiss()
                                    } catch { self.error = error.localizedDescription }
                                }
                            }
                            .buttonStyle(.glassProminent)
                        } else {
                            Text("Connect to your Mac to review and run this app.").foregroundStyle(.secondary)
                        }
                    }
                    JSONUIRenderer(spec: app.spec)
                        .disabled(app.code != nil)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle(app.title)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
        .sensoryFeedback(.selection, trigger: busy) { $1 }
        .runtimeOperation(busy: busy, error: $error)
        .runtimeSize()
    }
}
