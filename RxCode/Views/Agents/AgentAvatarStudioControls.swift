import RxAuthSwift
import RxCodeChatKit
import RxCodeCore
import SwiftUI

struct LocalAvatarModels: View {
    @Environment(AppState.self) private var appState
    @Bindable var session: PetLookCreationSession
    @State private var models: [FlowcyMediaModel] = []

    var body: some View {
        MediaModelMenu(kind: .image, selection: $session.imageSelection, installed: appState.localModels.installed, cloudModels: models)
            .task {
                guard appState.rxAuth.isAuthenticated else { return }
                do { models = try await FlowcyMediaClient(auth: appState.rxAuth).allModels() }
                catch { if !Task.isCancelled, session.error == nil { session.error = error.localizedDescription } }
            }
    }
}

/// Error callout for the studio side panel. Server error codes such as
/// `GOOGLE_AI_NOT_CONFIGURED` are shown as a readable sentence with the code underneath.
struct StudioErrorRow: View {
    let message: String

    static func isCode(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isUppercase || $0.isNumber || $0 == "_" }
    }

    static func friendly(_ text: String) -> String {
        guard isCode(text) else { return text }
        if text.hasSuffix("_NOT_CONFIGURED") {
            return "Avatar generation isn't configured on the server yet."
        }
        let words = text.split(separator: "_").map { $0.count <= 2 ? String($0) : $0.lowercased() }
        let sentence = words.joined(separator: " ")
        return sentence.prefix(1).uppercased() + sentence.dropFirst() + "."
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text(Self.friendly(message))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                if Self.isCode(message) {
                    Text(message)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct CloudAvatarActivity: View {
    let status: CloudAvatarStatus?
    let statusError: String?
    @Binding var restore: CloudAvatarStatus.Run?

    var body: some View {
        if let status {
            if let run = status.activeGeneration, status.isRunning {
                Section("In Progress") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(run.title).font(.headline)
                        if let total = run.totalLayers, total > 0 {
                            ProgressView(value: Double(min(run.completedLayers ?? 0, total)), total: Double(total))
                        } else if run.designPlan == nil, let total = run.poses?.count, total > 0 {
                            ProgressView(value: Double(min(run.livePoses?.count ?? 0, total)), total: Double(total))
                        }
                        Text(status.progressLabel).font(.callout).foregroundStyle(.secondary)
                    }
                    if let detail = run.refinement ?? run.prompt { Text(detail).foregroundStyle(.secondary) }
                }
            }
            Section("Generation History") {
                // The running generation has its own section above.
                let finished = status.history.filter { !status.isRunning || $0.id != status.activeGeneration?.id }
                if finished.isEmpty {
                    Text("No generations yet.").foregroundStyle(.secondary)
                }
                ForEach(finished) { run in
                    historyRow(run, isBusy: status.isRunning)
                }
            }
        } else if statusError == nil {
            Section {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading avatar status…").foregroundStyle(.secondary)
                }
            }
        }
    }

    private func historyRow(_ run: CloudAvatarStatus.Run, isBusy: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Group {
                switch run.status {
                case "succeeded": Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case "failed": Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                case "pending": ProgressView().controlSize(.mini)
                default: Image(systemName: "circle.dashed").foregroundStyle(.secondary)
                }
            }
            .frame(width: 18, height: 18)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(run.title).font(.callout.weight(.semibold)).lineLimit(2)
                    Spacer(minLength: 6)
                    if run.isCurrent {
                        Text("Current")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.18), in: .capsule)
                            .foregroundStyle(Color.accentColor)
                    }
                }
                if let error = run.error {
                    Text(StudioErrorRow.friendly(error)).font(.caption).foregroundStyle(.red).lineLimit(3)
                } else if let detail = run.refinement ?? run.prompt, !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                }
                HStack {
                    Text(run.stage.replacingOccurrences(of: "_", with: " ").capitalized)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Spacer()
                    if run.designPlan == nil, !run.isCurrent, run.storageKey != nil, run.status == "succeeded" {
                        Button("Restore…") { restore = run }
                            .controlSize(.small)
                            .disabled(isBusy)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }
}
