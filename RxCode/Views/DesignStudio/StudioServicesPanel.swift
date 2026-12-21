import Combine
import SwiftUI

@MainActor @Observable
final class StudioServicesModel {
    let scope: StudioServiceScope
    private var versions = [String: String]()
    private(set) var revision = 0
    private(set) var ready = false
    var failure: String?

    init(scope: StudioServiceScope) { self.scope = scope }

    func refresh() async {
        do {
            versions = try await StudioServices.shared.editor(for: scope).snapshot()
            ready = true
            revision += 1
        } catch { failure = error.localizedDescription }
    }

    func version(_ service: String) -> String { versions[service] ?? "" }

    func setEnabled(_ name: String, _ enabled: Bool) async throws {
        try await StudioServices.shared.editor(for: scope).setEnabled(name, enabled)
        await refresh()
    }

    func disable(_ name: String) async throws { try await setEnabled(name, false) }

    @discardableResult
    func call(_ op: String, _ args: [String: Any] = [:], version: String? = nil,
              reportResetFailure: (@MainActor @Sendable (String) -> Void)? = nil) async throws -> Any {
        let name = String(op.prefix(while: { $0 != "." }))
        let request = try JSONSerialization.data(withJSONObject: [
            "op": op, "args": args, "version": version ?? self.version(name)
        ])
        let data = try await StudioServices.shared.editor(for: scope).execute(request, reportResetFailure: reportResetFailure)
        guard let result = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = result["value"] else { throw StudioServiceError("Invalid service response.") }
        return value
    }
}

struct StudioServicesPanel: View {
    enum Tab: String, CaseIterable {
        case database, cache, users, containers

        var title: String {
            switch self {
            case .database: "Database"
            case .cache: "Cache"
            case .users: "Test Users"
            case .containers: "Containers"
            }
        }
        var symbol: String {
            switch self {
            case .database: "tablecells"
            case .cache: "bolt.horizontal"
            case .users: "person.2"
            case .containers: "shippingbox"
            }
        }
        var description: String {
            switch self {
            case .database: "Create sample tables or import a copy of a SQLite database."
            case .cache: "Run a private Redis-compatible server for this plan. Setup may download Valkey."
            case .users: "Create local accounts to try sign-in flows in your preview."
            case .containers: ""
            }
        }
    }

    @State private var model: StudioServicesModel
    @Binding var tab: Tab
    let close: () -> Void
    @State private var busy = false

    init(scope: StudioServiceScope, tab: Binding<Tab>, close: @escaping () -> Void) {
        _model = State(initialValue: StudioServicesModel(scope: scope))
        _tab = tab
        self.close = close
    }

    private var enabled: Bool { !model.version(tab.rawValue).isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Test Services", systemImage: "externaldrive.connected.to.line.below").font(.headline)
                Spacer()
                Button("Close Test Services", systemImage: "xmark.circle.fill", action: close)
                    .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
            }.padding(.horizontal, 14).padding(.top, 14)
            Picker("Service", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { item in Text(item.title).tag(item) }
            }
            .pickerStyle(.segmented).labelsHidden().padding(12)
            Divider()
            if tab == .containers {
                StudioContainersTab(scope: model.scope)
            } else if !model.ready {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if enabled {
                HStack {
                    Label(tab.title, systemImage: tab.symbol).font(.headline)
                    Spacer()
                    Toggle("Enabled", isOn: Binding(get: { enabled }, set: toggle))
                        .toggleStyle(.switch).controlSize(.small)
                }.padding(.horizontal, 14).padding(.vertical, 10)
                Divider()
                Group {
                    switch tab {
                    case .database: StudioDatabaseTab(model: model)
                    case .cache: StudioCacheTab(model: model)
                    case .users: StudioUsersTab(model: model)
                    case .containers: EmptyView()
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label(tab.title, systemImage: tab.symbol)
                } description: {
                    Text(tab.description)
                } actions: {
                    Button("Enable \(tab.title)") { toggle(true) }.buttonStyle(.borderedProminent)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxHeight: .infinity)
        .disabled(busy)
        .overlay { if busy { ProgressView().padding().glassEffect() } }
        .task { await model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .studioEditorChanged)
            .merge(with: NotificationCenter.default.publisher(for: .studioPreviewChanged))) { note in
                guard note.object as? StudioServiceScope == model.scope else { return }
                Task { await model.refresh() }
            }
        .alert("Test Services", isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } })) {
            Button("OK") { model.failure = nil }
        } message: { Text(model.failure ?? "") }
    }

    private func toggle(_ value: Bool) {
        let service = tab.rawValue
        busy = true
        Task {
            defer { busy = false }
            do { try await model.setEnabled(service, value) }
            catch { model.failure = error.localizedDescription }
        }
    }
}
