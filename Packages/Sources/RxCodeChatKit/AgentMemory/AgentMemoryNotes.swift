import RxCodeCore
import SwiftUI

struct AgentMemoryNotes: View {
    let source: AgentMemorySource
    let connected: Bool
    @Binding var editor: AgentMemoryNoteEditor.Draft?
    @State private var loaded: [AgentMemoryNote]?
    @State private var deleting: AgentMemoryNote?
    @State private var busy = false
    @State private var error: String?
    @State private var notice: LocalizedStringKey?
    @State private var successes = 0

    private var notes: [AgentMemoryNote]? { source.notes?() ?? loaded }

    var body: some View {
        Group {
            if let notes, !notes.isEmpty {
                List(notes) { note in row(note) }
            } else if notes == nil && connected {
                ProgressView()
            } else if notes == nil {
                ContentUnavailableView("Not Connected", systemImage: "network.slash",
                    description: Text("Connect to \(source.host ?? source.name) to see this memory."))
            } else {
                ContentUnavailableView {
                    Label("No Memory Yet", systemImage: "brain")
                } description: {
                    Text("\(source.name) saves preferences, facts and decisions here as you talk.")
                } actions: {
                    Button("Add Note") { editor = .init() }.buttonStyle(.borderedProminent).disabled(!connected)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: connected) {
            guard connected, source.notes == nil else { return }
            // The agent can save a note at any time, here or on another device.
            while !Task.isCancelled {
                do {
                    loaded = try await source.perform(.notes, source.agent).notes ?? []
                } catch {
                    if !Task.isCancelled, loaded == nil {
                        loaded = []
                        self.error = error.localizedDescription
                    }
                }
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .sheet(item: $editor) { draft in
            AgentMemoryNoteEditor(source: source, draft: draft) { saved($0, notice: "Memory saved") }
        }
        .confirmationDialog(
            "Delete this memory note?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible, presenting: deleting
        ) { note in
            Button("Delete Note", role: .destructive) { delete(note) }
        } message: { _ in
            Text("\(source.name) will no longer remember it.")
        }
        .alert("Memory", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
        .disabled(busy)
        .runtimeFeedback(activity: busy ? "Deleting…" : nil, notice: $notice, successes: successes)
        .sensoryFeedback(.error, trigger: error) { $1 != nil }
        .sensoryFeedback(.selection, trigger: editor?.id) { $1 != nil }
        .sensoryFeedback(.warning, trigger: deleting?.id) { $1 != nil }
    }

    private func row(_ note: AgentMemoryNote) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label { Text(note.kind.displayName) } icon: { Image(systemName: note.kind.systemImage) }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(source.tint)
                Spacer()
                // Text saved by an older app has no date.
                if note.updatedAt > .distantPast {
                    Text(note.updatedAt, format: .relative(presentation: .named))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Menu { actions(note) } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.button)
                    .buttonStyle(.borderless)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(!connected)
                    .accessibilityLabel("Note actions")
            }
            MarkdownContentView(text: note.content, style: .rxCodeCompact)
        }
        .padding(.vertical, 4)
        .contextMenu { if connected { actions(note) } }
    }

    @ViewBuilder private func actions(_ note: AgentMemoryNote) -> some View {
        Button("Edit Note…", systemImage: "pencil") { editor = .init(note: note) }
        Button("Delete Note…", systemImage: "trash", role: .destructive) { deleting = note }
    }

    private func saved(_ reply: AgentMemoryReply, notice: LocalizedStringKey) {
        if let notes = reply.notes { loaded = notes }
        self.notice = notice
        successes += 1
    }

    private func delete(_ note: AgentMemoryNote) {
        busy = true
        Task {
            defer { busy = false }
            do { saved(try await source.perform(.deleteNote(note.id), source.agent), notice: "Note deleted") }
            catch { self.error = error.localizedDescription }
        }
    }
}

struct AgentMemoryNoteEditor: View {
    struct Draft: Identifiable {
        let id: UUID
        let isNew: Bool
        var content = ""
        var kind = AgentMemoryNote.Kind.preference

        init() {
            id = UUID()
            isNew = true
        }

        init(note: AgentMemoryNote) {
            id = note.id
            isNew = false
            content = note.content
            kind = note.kind
        }
    }

    @Environment(\.dismiss) private var dismiss
    let source: AgentMemorySource
    @State var draft: Draft
    let saved: (AgentMemoryReply) -> Void
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Picker("Type", selection: $draft.kind) {
                    ForEach(AgentMemoryNote.Kind.allCases, id: \.self) { kind in
                        Label { Text(kind.displayName) } icon: { Image(systemName: kind.systemImage) }.tag(kind)
                    }
                }
                Section {
                    TextEditor(text: $draft.content)
                        .frame(minHeight: 200)
                        .accessibilityLabel("Note")
                        .accessibilityIdentifier("agent-memory-note-text")
                } header: {
                    Text("Note")
                } footer: {
                    Text("\(source.name) reads its notes before each reply.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle(draft.isNew ? "New Note" : "Edit Note")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(draft.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .overlay { if busy { ProgressView("Saving…").padding(20).glassEffect(.regular, in: .rect(cornerRadius: 20)) } }
        .alert("Could Not Save Note", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
        .sensoryFeedback(.error, trigger: error) { $1 != nil }
        .runtimeSize()
    }

    private func save() {
        busy = true
        Task {
            defer { busy = false }
            do {
                let request: AgentMemoryRequest = draft.isNew
                    ? .addNote(content: draft.content, kind: draft.kind)
                    : .updateNote(draft.id, content: draft.content, kind: draft.kind)
                saved(try await source.perform(request, source.agent))
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
