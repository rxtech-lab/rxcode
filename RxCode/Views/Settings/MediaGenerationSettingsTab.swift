import RxCodeCore
import SwiftUI

struct MediaModelMenu: View {
    let kind: MediaGenerationKind
    @Binding var selection: MediaGenerationSelection?
    let installed: [LocalModelInfo]
    let cloudModels: [FlowcyMediaModel]

    var isSettingsCard = false

    var body: some View {
        if isSettingsCard {
            Menu {
                choices
            } label: {
                HStack(spacing: 8) {
                    if let provider = selection?.provider, provider != .codex {
                        Image(systemName: provider == .flowcy ? "cloud" : "desktopcomputer")
                            .foregroundStyle(.secondary)
                    }
                    Text(modelName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .frame(minHeight: 32)
                .background(ClaudeTheme.surfaceSecondary, in: .rect(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(ClaudeTheme.border) }
                .contentShape(.rect)
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .accessibilityLabel("\(kind.title) model")
            .accessibilityValue(label)
            .help(label)
        } else {
            Menu { choices } label: { Text(label).lineLimit(1) }
                .menuStyle(.borderedButton)
        }
    }

    @ViewBuilder private var choices: some View {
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
    }

    private var label: String {
        selection?.provider == .flowcy ? "Flowcy · \(modelName)" : modelName
    }

    private var modelName: String {
        guard let selection else { return "Choose \(kind.title) Model" }
        switch selection.provider {
        case .codex: return "Codex Image Generation"
        case .local: return installed.first { $0.id == selection.model }?.displayName ?? "Unavailable: \(selection.model)"
        case .flowcy:
            guard let model = cloudModels.first(where: { $0.id == selection.model && $0.supports(kind) }) else {
                return "Unavailable: \(selection.model)"
            }
            return model.alias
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
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Agent Media Tools")
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text("Default models for Claude, Codex, ACP clients, and local agents.")
                        .foregroundStyle(.secondary)
                }

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 240, maximum: 360), spacing: 12)], spacing: 12) {
                    ForEach(MediaGenerationKind.allCases) { kind in
                        modelCard(kind)
                    }
                }

                cloudSection
            }
            .frame(maxWidth: 732, alignment: .leading)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func modelCard(_ kind: MediaGenerationKind) -> some View {
        let selected = preferences.selection(kind)
        let configurable = selected?.provider == .flowcy && models.contains {
            $0.id == selected?.model && $0.supports(kind)
        }
        return VStack(spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: kind.icon)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(kind.tint)
                    .frame(width: 36, height: 36)
                    .background(kind.tint.opacity(0.14), in: .rect(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(kind.title).font(.headline)
                    Text(kind.purpose).font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button { edit(kind) } label: {
                    Image(systemName: "slider.horizontal.3")
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.borderless)
                .help(configurable ? "Configure \(kind.title) Options" : "Options require an available Flowcy model.")
                .accessibilityLabel("Configure \(kind.title) Options")
                .disabled(!configurable)
            }

            if kind == .music, selected == nil, !models.contains(where: { $0.supports(.music) }) {
                Text(signedIn ? "No music models available" : "Sign in to Flowcy")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            } else {
                MediaModelMenu(kind: kind, selection: Binding(
                    get: { preferences.selection(kind) },
                    set: { preferences.selections[kind.rawValue] = $0 }
                ), installed: installed, cloudModels: models, isSettingsCard: true)
            }
        }
        .padding(14)
        .background(ClaudeTheme.surfacePrimary, in: .rect(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(ClaudeTheme.border) }
    }

    private var cloudSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            HStack(spacing: 10) {
                Image(systemName: "cloud.fill")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Flowcy Cloud").font(.headline)
                    Group {
                        if signedIn {
                            Text("\(models.count) media models available")
                        } else {
                            Text("Sign in to Flowcy to load cloud models.")
                        }
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Refresh Models", systemImage: "arrow.clockwise", action: refresh)
                    .disabled(!signedIn)
            }
            Text("Cloud generation uses your Flowcy allowance. Agents can override options per request.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}

private extension MediaGenerationKind {
    var purpose: LocalizedStringKey {
        switch self {
        case .image: "Photos and illustrations"
        case .video: "Clips and animations"
        case .music: "Songs and instrumentals"
        case .audio: "Speech and voiceovers"
        }
    }

    var tint: Color {
        switch self {
        case .image: .blue
        case .video: .purple
        case .music: .pink
        case .audio: .teal
        }
    }

    var icon: String {
        switch self {
        case .image: "photo.fill"
        case .video: "video.fill"
        case .music: "music.note"
        case .audio: "waveform"
        }
    }
}
