import RxCodeChatKit
import RxCodeCore
import SwiftUI
import UniformTypeIdentifiers

struct ProjectFolderModifier: ViewModifier {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var window
    @Environment(\.controlActiveState) private var activeState
    @State private var choosing = false
    @State private var selection: Project?
    @State private var saving = false
    @State private var failure: String?

    private struct ObservationKey: Equatable {
        let id: UUID
        let path: String
        let session: String?
        let active: Bool
    }

    func body(content: Content) -> some View {
        let project = appState.chatProject(in: window)
        let key = project.map {
            ObservationKey(id: $0.id, path: $0.path, session: window.currentSessionId, active: activeState == .key)
        }
        content
            .environment(\.projectFolderPicker, project == nil ? nil : Binding(
                get: { choosing },
                set: { presented in
                    if presented { selection = project }
                    choosing = presented
                }
            ))
            .task(id: key) {
                if key != nil { await appState.observeProjectFolder(in: window) }
            }
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
                guard let selection else { return }
                Task {
                    saving = true
                    defer { saving = false }
                    do {
                        try await appState.changeProjectFolder(selection, to: result.get(), in: window)
                    } catch where (error as NSError).code == NSUserCancelledError {
                        return
                    } catch {
                        failure = error.localizedDescription
                    }
                }
            }
            .fileDialogDefaultDirectory(project.map { URL(fileURLWithPath: $0.path, isDirectory: true).deletingLastPathComponent() })
            .fileDialogMessage("Choose the folder to use for this project and its existing threads.")
            .overlay {
                if saving {
                    ProgressView("Updating project folder…")
                        .padding()
                        .background(.regularMaterial, in: .rect(cornerRadius: 12))
                }
            }
            .alert("Couldn’t change the project folder", isPresented: Binding(
                get: { failure != nil }, set: { if !$0 { failure = nil } }
            )) {
                Button("OK") { failure = nil }
            } message: { Text(failure ?? "") }
    }
}
