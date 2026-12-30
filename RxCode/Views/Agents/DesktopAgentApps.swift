import SwiftUI
import RxCodeCore
import RxCodeChatKit

struct DesktopAgentApps: View {
    @Environment(AppState.self) private var state
    let owner: String
    var selected: UUID?
    var proposal: [String: JSONValue]?
    var runtime: RemoteAgentContact?
    @State private var issue: String?

    var body: some View {
        let store = state.agentApps
        AgentAppsView(apps: store.apps.filter { $0.owner == owner }, selected: selected,
                      runtime: runtime, add: { app in
                          guard runtime?.appOwner == owner, let code = app.code else { throw AgentAppError.invalid }
                          try await store.install(owner: owner, title: app.title, spec: app.spec, code: code)
                      },
                      code: { store.code($0) }, perform: { try await store.perform($0) })
            .frame(minWidth: 360, minHeight: 380, maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                if let message = issue ?? store.storageError {
                    Text(verbatim: message).padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .task(id: selected) {
                guard let selected, let proposal, let json = proposal["app"], store.code(selected) == nil else { return }
                do {
                    let payload = try JSONUITool.validated(.object(proposal))
                    try await store.install(owner: owner, title: payload.payload.title ?? "App",
                                            spec: payload.spec, code: AgentAppCode(json: json))
                } catch { issue = error.localizedDescription }
            }
    }
}
