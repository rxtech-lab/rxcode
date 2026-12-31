import RxCodeCore
import SwiftUI

struct ComponentsSettingsTab: View {
    @Environment(AppState.self) private var appState
    @State private var removing: FlowcyComponent?
    @State private var failure: String?
    @State private var status: String?
    @State private var working: FlowcyComponent?
    private let activity = ComponentActivity.shared

    var body: some View {
        let _ = activity.revision
        Form {
            Section {
                row(.mlx, "Runs local text and decision models on Apple silicon.")
                row(.player, "Opens Design Studio previews in iOS Simulator.")
            } header: { Text("Optional tools") }
            Section {
                ForEach(FlowcyComponent.allCases.filter(\.isPet)) { component in
                    row(component, "24 frames per pose and animated speech")
                }
            } header: { Text("Pet animations") }
            footer: { Text("Compact avatars are always available. Full animations download when you choose a pet and work offline after installation.") }
        }
        .formStyle(.grouped)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .disabled(working != nil)
        .overlay(alignment: .bottom) {
            if let status {
                Text(status).padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule()).padding().allowsHitTesting(false)
            }
        }
        .confirmationDialog("Remove component?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { component in
            Button("Remove \(component.title)", role: .destructive) { change(component, remove: true) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("Saved models, projects, and custom pets stay on this Mac.") }
        .alert("Unable to Change Component", isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) { Button("OK") {} } message: { Text(failure ?? "") }
    }

    private func row(_ component: FlowcyComponent, _ description: LocalizedStringKey) -> some View {
        let installed = component.complete(at: component.folder)
        let update = !installed && component.hasPreviousVersion
        return HStack(spacing: 12) {
            if component.isPet {
                PetSpriteView(character: PetCharacter.preset(component.rawValue, folder: nil),
                              state: PetState(), size: 42, isAnimationActive: false)
            } else {
                Image(systemName: component == .mlx ? "cpu" : "iphone")
                    .font(.title2).foregroundStyle(ClaudeTheme.accent).frame(width: 42)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(component.title).font(.headline)
                Text(description).font(.callout).foregroundStyle(.secondary)
                if let pin = component.pin {
                    let size = ByteCountFormatter.string(fromByteCount: pin.bytes, countStyle: .file)
                    Text(installed ? "Installed · v\(pin.version)" : "\(size) download · v\(pin.version)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if activity.busy.contains(component) || working == component {
                ProgressView().controlSize(.small)
            } else if installed {
                Button("Remove…") { removing = component }
            } else {
                Button(update ? "Update" : "Install") { change(component, remove: false) }
                    .disabled(component.pin == nil)
            }
        }
        .padding(.vertical, 5)
    }

    private func change(_ component: FlowcyComponent, remove: Bool) {
        working = component
        status = remove ? "Removing \(component.title)…" : "Installing \(component.title)…"
        Task {
            do {
                if component == .mlx {
                    if remove { try await appState.localModels.removeMLXRuntime() }
                    else { try await appState.localModels.installRuntime(for: .mlx) }
                } else if remove {
                    try await ComponentStore.shared.remove(component)
                } else {
                    _ = try await ComponentStore.shared.install(component)
                }
                status = remove ? "\(component.title) removed" : "\(component.title) installed"
            } catch is CancellationError { status = nil }
            catch { status = nil; failure = error.localizedDescription }
            working = nil
            let message = status
            try? await Task.sleep(for: .seconds(2))
            if status == message { status = nil }
        }
    }
}
