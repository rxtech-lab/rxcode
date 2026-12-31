import RxCodeChatKit
import RxCodeCore
import SwiftUI

/// The RxCode Agent entry in Settings → Agent. Always shown: it is the one
/// agent that needs nothing installed outside RxCode.
struct LocalAgentSettingsRow: View {
    @Environment(AppState.self) private var appState
    @State private var showModels = false
    @State private var showRuntimes = false

    private var store: LocalModelStore { appState.localModels }

    var body: some View {
        AgentSettingsCard {
            AgentClientIconTile(glyph: .symbol("desktopcomputer", ClaudeTheme.accent))
        } content: {
            HStack(spacing: 6) {
                Text("Flowcy Agent")
                    .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
                AgentClientTag(text: String(localized: "Local"))
                LocalServerStatusBadge(status: store.serverStatus)
            }
            Text("Runs open-weight models from Hugging Face on this Mac, with opencode-style tools.")
                .font(.system(size: ClaudeTheme.size(11)))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Text(summary)
                .font(.system(size: ClaudeTheme.size(10)))
                .foregroundStyle(ClaudeTheme.textTertiary)
        } trailing: {
            Menu("Manage…") {
                Button("Models…") { showModels = true }
                Button("Runtimes…") { showRuntimes = true }
            }
            .fixedSize()
            .controlSize(.small)
        }
        .sheet(isPresented: $showModels) {
            LocalModelsSheet()
                .localModelsSheetFrame()
        }
        .sheet(isPresented: $showRuntimes) {
            LocalRuntimesSheet()
                .frame(minWidth: 620, idealWidth: 680, minHeight: 520, idealHeight: 580)
        }
    }

    private var summary: String {
        var parts: [String] = []
        parts.append(store.runtime.map { "llama.cpp \($0.version)" } ?? "llama.cpp not installed")
        if let mlx = store.mlxRuntime { parts.append("MLX \(mlx.version)") }
        parts.append(store.installed.isEmpty
            ? "No models downloaded"
            : "\(store.installed.count) model\(store.installed.count == 1 ? "" : "s") downloaded")
        return parts.joined(separator: " · ")
    }
}

struct LocalServerStatusBadge: View {
    let status: LlamaServerStatus

    var body: some View {
        switch status {
        case .running:
            badge("Loaded", color: ClaudeTheme.statusSuccess)
        case .loading:
            badge("Loading…", color: ClaudeTheme.statusWarning)
        case .failed:
            badge("Failed", color: ClaudeTheme.statusError)
        case .stopped:
            EmptyView()
        }
    }

    private func badge(_ text: LocalizedStringKey, color: Color) -> some View {
        Text(text)
            .font(.system(size: ClaudeTheme.size(10), weight: .medium))
            .foregroundStyle(color)
    }
}
