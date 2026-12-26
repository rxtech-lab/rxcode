import RuntimeProtocol
import SwiftUI

struct RuntimeFiles: View {
    let machine: ExecutionMachine
    let workspace: RuntimeWorkspace
    var path = ""
    @State private var names: [String]?
    @State private var failure: String?
    @State private var editing: Entry?
    @State private var revision = UUID()
    @Environment(\.dismiss) private var dismiss

    private struct Entry: Identifiable {
        let id = UUID()
        let name: String
    }

    var body: some View {
        List {
            Section(machine.name) {
                ForEach(names ?? [], id: \.self) { name in
                    if name.hasSuffix("/") {
                        NavigationLink {
                            RuntimeFiles(machine: machine, workspace: workspace, path: path + name)
                        } label: {
                            Label(String(name.dropLast()), systemImage: "folder")
                        }
                    } else {
                        Button(name, systemImage: "doc") { editing = Entry(name: name) }
                    }
                }
            }
        }
        .overlay {
            if let failure {
                ContentUnavailableView(
                    "Folder unavailable", systemImage: "exclamationmark.triangle", description: Text(failure)
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if names == nil {
                ProgressView()
            } else if names?.isEmpty == true {
                ContentUnavailableView("Empty folder", systemImage: "folder").frame(
                    maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(path.isEmpty ? "Files" : path)
        .toolbar {
            ToolbarItem {
                Button("New File", systemImage: "plus") { editing = Entry(name: "") }
                    .disabled(
                        RuntimeDirectory.shared.statuses[machine.id]?.permissions.contains(.modify) != true)
            }
            ToolbarItem { Button("Refresh", systemImage: "arrow.clockwise") { revision = UUID() } }
        }
        .task(id: revision) {
            failure = nil
            do {
                let directory = path.isEmpty ? "" : String(path.dropLast())
                names = try await RuntimeDirectory.shared.request(
                    .list(workspace.id, path: directory), on: machine
                ).files
            } catch { failure = error.localizedDescription }
        }
        .sheet(item: $editing, onDismiss: { revision = UUID() }) { entry in
            RuntimeFileEditor(machine: machine, workspace: workspace, path: path, original: entry.name)
        }
    }
}

private struct RuntimeFileEditor: View {
    let machine: ExecutionMachine
    let workspace: RuntimeWorkspace
    let path: String
    let original: String
    @State private var name = ""
    @State private var content = ""
    @State private var revision: String?
    @State private var busy = false
    @State private var ready = false
    @State private var renaming = false
    @State private var newName = ""
    @State private var deleting = false
    @State private var saved = ""
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss
    private let directory = RuntimeDirectory.shared

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading) {
                Text(machine.name + "  ·  " + workspace.path + "/" + path).foregroundStyle(.secondary)
                if original.isEmpty { TextField("File name", text: $name) }
                TextEditor(text: $content).font(.body.monospaced())
                    .disabled(
                        !ready || busy || directory.statuses[machine.id]?.permissions.contains(.modify) != true)
            }.padding()
                .navigationTitle(original.isEmpty ? "New File" : original)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                    if !original.isEmpty, let revision,
                        directory.statuses[machine.id]?.permissions.contains(.modify) == true
                    {
                        ToolbarItem {
                            Menu {
                                Button("Rename…", systemImage: "pencil") {
                                    newName = original
                                    renaming = true
                                }
                                Button("Delete…", systemImage: "trash", role: .destructive) { deleting = true }
                            } label: {
                                Label("File Actions", systemImage: "ellipsis.circle")
                            }
                            .disabled(busy || content != saved)
                            .confirmationDialog(
                                "Delete \(original) on \(machine.name)?", isPresented: $deleting,
                                titleVisibility: .visible
                            ) {
                                Button("Delete", role: .destructive) {
                                    perform(.delete(workspace.id, path: path + original, revision: revision))
                                }
                            }
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            perform(
                                .save(workspace.id, path: path + name, data: Data(content.utf8), revision: revision))
                        }.disabled(
                            !ready || busy || name.isEmpty || name.contains("/")
                                || directory.statuses[machine.id]?.permissions.contains(.modify) != true)
                    }
                }
                .sheet(isPresented: $renaming) {
                    NavigationStack {
                        Form {
                            Section(machine.name) {
                                TextField("File name", text: $newName)
                            }
                        }
                        .formStyle(.grouped)
                        .navigationTitle("Rename " + original)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { renaming = false } }
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Rename") {
                                    guard let revision else { return }
                                    renaming = false
                                    perform(
                                        .rename(workspace.id, path: path + original, name: newName, revision: revision))
                                }.disabled(newName.isEmpty || newName == original || newName.contains("/"))
                            }
                        }
                    }.runtimeSize()
                }
                .task {
                    name = original
                    await load()
                }
                .overlay { if busy { ProgressView() } }
                .alert(
                    "File on \(machine.name)",
                    isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
                ) {
                    Button("Keep Draft", role: .cancel) {}
                    if !original.isEmpty {
                        Button("Discard and Reload", role: .destructive) { Task { await load() } }
                    }
                } message: {
                    Text(failure ?? "")
                }
        }.runtimeSize()
    }
    private func perform(_ command: RuntimeCommand) {
        busy = true
        Task {
            defer { busy = false }
            do {
                _ = try await directory.request(command, on: machine)
                dismiss()
            } catch { failure = error.localizedDescription }
        }
    }
    private func load() async {
        guard !original.isEmpty else {
            ready = true
            return
        }
        busy = true
        defer { busy = false }
        do {
            let file = try await directory.request(
                .read(workspace.id, path: path + original), on: machine)
            guard let data = file.data, let text = String(data: data, encoding: .utf8),
                !text.contains("\0")
            else {
                throw RuntimeFailure("Only UTF-8 text files can be edited here")
            }
            content = text
            saved = text
            revision = file.revision
            ready = true
        } catch { failure = error.localizedDescription }
    }
}
