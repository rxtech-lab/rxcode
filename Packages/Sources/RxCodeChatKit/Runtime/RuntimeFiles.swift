import RuntimeProtocol
import SwiftUI

struct RuntimeFiles: View {
    let machine: ExecutionMachine
    let workspace: RuntimeWorkspace
    var path = ""
    @State private var names: [String]?
    @State private var failure: String?
    @State private var creating = false
    @State private var preview: RuntimeFileReference?
    @State private var revision = UUID()
    private var allowed: Bool { RuntimeDirectory.shared.statuses[machine.id]?.allows(.projects) == true }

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
                        Button(name, systemImage: "doc") {
                            preview = RuntimeFileReference(
                                machineID: machine.id, workspace: workspace, link: .init(path: path + name))
                        }
                    }
                }
            }
        }
        .overlay {
            if !allowed {
                ContentUnavailableView("Project access required", systemImage: "lock")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let failure {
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
                Button("New File", systemImage: "plus") { creating = true }
                    .disabled(
                        RuntimeDirectory.shared.statuses[machine.id]?.allows(.modifyProjects) != true)
            }
            ToolbarItem { Button("Refresh", systemImage: "arrow.clockwise") { revision = UUID() } }
        }
        .task(id: revision) {
            guard allowed else { return }
            failure = nil
            do {
                let directory = path.isEmpty ? "" : String(path.dropLast())
                let reply = try await RuntimeDirectory.shared.request(
                    .list(workspace.id, path: directory), on: machine
                )
                guard allowed, !Task.isCancelled else { return }
                names = reply.files
            } catch { failure = error.localizedDescription }
        }
        .onChange(of: allowed) { _, permitted in
            if !permitted {
                names = nil
                preview = nil
                creating = false
            }
            revision = UUID()
        }
        .sheet(isPresented: $creating, onDismiss: { revision = UUID() }) {
            RuntimeFileEditor(machine: machine, workspace: workspace, path: path, original: "")
        }
        .sheet(item: $preview, onDismiss: { revision = UUID() }) { reference in
            RuntimeFilePreview(reference: reference, machine: machine)
        }
        .sensoryFeedback(.selection, trigger: preview?.id) { $1 != nil }
        .sensoryFeedback(.selection, trigger: creating) { $1 }
    }
}

struct RuntimeFileEditor: View {
    let machine: ExecutionMachine
    let workspace: RuntimeWorkspace
    let path: String
    let original: String
    var onSave: () -> Void = {}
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
                        !ready || busy || directory.statuses[machine.id]?.allows(.modifyProjects) != true)
            }.padding()
                .navigationTitle(original.isEmpty ? "New File" : original)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                    if !original.isEmpty, let revision,
                        directory.statuses[machine.id]?.allows(.modifyProjects) == true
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
                                || directory.statuses[machine.id]?.allows(.modifyProjects) != true)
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
                onSave()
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
