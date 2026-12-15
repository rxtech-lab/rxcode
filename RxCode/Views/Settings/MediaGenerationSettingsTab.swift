import RxCodeCore
import SwiftUI

struct MediaModelMenu: View {
    let kind: MediaGenerationKind
    @Binding var selection: MediaGenerationSelection?
    let installed: [LocalModelInfo]
    let cloudModels: [FlowcyMediaModel]

    var body: some View {
        Menu {
            Button("None") { selection = nil }
            if kind == .image {
                Section("Codex") { Button("Codex Image Generation") { selection = .codex } }
            }
            let downloaded = installed.filter { kind.supports($0) }
            if !downloaded.isEmpty {
                Section("Downloaded Models") {
                    ForEach(downloaded) { model in
                        Button(model.displayName) { selection = .init(provider: .local, model: model.id) }
                    }
                }
            }
            let available = cloudModels.filter { $0.supports(kind) }
            ForEach(Set(available.map(\.provider)).sorted(), id: \.self) { provider in
                Section("Flowcy · \(provider.capitalized)") {
                    ForEach(available.filter { $0.provider == provider }) { model in
                        Button(model.alias) { selection = .init(provider: .flowcy, model: model.id) }
                    }
                }
            }
        } label: {
            Text(label).lineLimit(1)
        }
        .menuStyle(.borderedButton)
    }

    private var label: String {
        guard let selection else { return "Choose \(kind.title) Model" }
        switch selection.provider {
        case .codex: return "Codex Image Generation"
        case .local: return installed.first { $0.id == selection.model }?.displayName ?? "Unavailable: \(selection.model)"
        case .flowcy:
            guard let model = cloudModels.first(where: { $0.id == selection.model && $0.supports(kind) }) else {
                return "Unavailable: \(selection.model)"
            }
            return "Flowcy · \(model.alias)"
        }
    }
}

struct MediaGenerationSettingsTab: View {
    @Environment(AppState.self) private var appState
    @State private var preferences = MediaGenerationPreferences.shared
    @State private var models: [FlowcyMediaModel] = []
    @State private var loading = false
    @State private var error: String?

    @State private var editing: MediaGenerationKind?

    var body: some View {
        MediaGenerationForm(preferences: preferences, installed: appState.localModels.installed,
                            models: models, signedIn: appState.rxAuth.isAuthenticated,
                            edit: { editing = $0 }, refresh: { Task { await load() } })
        .disabled(loading)
        .task(id: appState.rxAuth.isAuthenticated) {
            models = []
            if appState.rxAuth.isAuthenticated { await load() }
        }
        .sheet(item: $editing) { kind in
            if let model = models.first(where: { $0.id == preferences.selection(kind)?.model }) {
                FlowcyMediaOptionsSheet(kind: kind, model: model, preferences: preferences,
                                        client: FlowcyMediaClient(auth: appState.rxAuth))
            }
        }
        .overlay { if loading { PetActionStatusOverlay(message: "Loading media models…").allowsHitTesting(false) } }
        .alert("Unable to Load Media Models", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let catalog = try await FlowcyMediaClient(auth: appState.rxAuth).allModels()
            try Task.checkCancellation()
            models = appState.rxAuth.isAuthenticated ? catalog : []
        }
        catch is CancellationError { }
        catch { self.error = error.localizedDescription }
    }
}

struct MediaGenerationForm: View {
    let preferences: MediaGenerationPreferences
    let installed: [LocalModelInfo]
    let models: [FlowcyMediaModel]
    let signedIn: Bool
    let edit: (MediaGenerationKind) -> Void
    let refresh: () -> Void

    var body: some View {
        Form {
            Section {
                ForEach(MediaGenerationKind.allCases) { kind in
                    let selected = preferences.selection(kind)
                    LabeledContent {
                        if kind == .music, selected == nil, !models.contains(where: { $0.supports(.music) }) {
                            Text(signedIn ? "No music models available" : "Sign in to Flowcy")
                                .foregroundStyle(.secondary)
                        } else {
                            MediaModelMenu(kind: kind, selection: Binding(
                                get: { preferences.selection(kind) },
                                set: { preferences.selections[kind.rawValue] = $0 }
                            ), installed: installed, cloudModels: models)
                            .frame(maxWidth: 320)
                        }
                        Button { edit(kind) } label: {
                            Image(systemName: "slider.horizontal.3")
                        }
                        .help("Configure \(kind.title) Options")
                        .accessibilityLabel("Configure \(kind.title) Options")
                        .disabled(selected?.provider != .flowcy || !models.contains { $0.id == selected?.model && $0.supports(kind) })
                    } label: {
                        Label(kind.title, systemImage: kind.icon)
                    }
                }
            } header: {
                Text("Agent Media Tools")
            } footer: {
                Text("Claude, Codex, ACP clients and local agents use these defaults. Choose Music for songs and instrumental tracks, or Narration for spoken text.")
            }
            Section {
                LabeledContent {
                    Button("Refresh Models", action: refresh).disabled(!signedIn)
                } label: {
                    Label("Flowcy Cloud", systemImage: "cloud")
                    if signedIn {
                        Text("\(models.count) media models available")
                    } else {
                        Text("Sign in to Flowcy to load cloud models.")
                    }
                }
            } footer: {
                Text("Cloud generation uses your Flowcy account allowance. Agents can override model options for individual requests.")
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private extension MediaGenerationKind {
    var icon: String {
        switch self {
        case .image: "photo"
        case .video: "film"
        case .music: "music.note"
        case .audio: "waveform"
        }
    }
}
