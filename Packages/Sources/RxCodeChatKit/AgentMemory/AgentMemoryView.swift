import RxCodeCore
import SwiftUI

/// Everything an agent remembers: notes, documents and a graph. Every agent uses
/// this view. The app supplies the graph, which handles its platform's input.
public struct AgentMemoryView<Graph: View, Settings: View>: View {
    private enum Section: CaseIterable, Identifiable {
        case notes, documents, graph
        var id: Self { self }
        var title: LocalizedStringKey {
            switch self {
            case .notes: "Default"
            case .documents: "NoSQL"
            case .graph: "Graph DB"
            }
        }
    }

    private let source: AgentMemorySource
    private let graph: ([AgentMemorySource.Scope], Binding<UUID>) -> Graph
    private let settings: Settings
    @State private var section = Section.notes
    @State private var scopes: [AgentMemorySource.Scope] = []
    @State private var scope: UUID
    @State private var editor: AgentMemoryNoteEditor.Draft?

    public init(
        source: AgentMemorySource,
        @ViewBuilder graph: @escaping (_ scopes: [AgentMemorySource.Scope], _ scope: Binding<UUID>) -> Graph,
        @ViewBuilder settings: () -> Settings
    ) {
        self.source = source
        self.graph = graph
        self.settings = settings()
        _scope = State(initialValue: source.agent)
    }

    public var body: some View {
        let connected = source.isConnected()
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("Memory Type", selection: $section) {
                    ForEach(Section.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 330, alignment: .leading)
                .accessibilityIdentifier("agent-memory-type")
                Spacer(minLength: 0)
                if section == .notes {
                    Button("Add Note", systemImage: "plus") { editor = .init() }
                        .labelStyle(.iconOnly)
                        .help("Add Note")
                        .disabled(!connected)
                        .accessibilityIdentifier("agent-memory-add-note")
                }
            }
            .padding(12)
            Divider()
            Group {
                if section == .notes {
                    AgentMemoryNotes(source: source, connected: connected, editor: $editor)
                } else if !connected {
                    ContentUnavailableView("Not Connected", systemImage: "network.slash",
                        description: Text("Connect to \(source.host ?? source.name) to see this memory."))
                } else if !source.hasDatabase {
                    ContentUnavailableView("Update Required", systemImage: "arrow.down.circle",
                        description: Text("Update the runtime on \(source.host ?? source.name) to use NoSQL and graph memory."))
                } else if section == .documents {
                    AgentMemoryDocuments(source: source, scopes: scopes, scope: $scope, settings: settings)
                } else {
                    graph(scopes, $scope)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .id(source.id)
        .sensoryFeedback(.selection, trigger: section)
        .task(id: "\(source.id) \(connected)") {
            guard connected, let load = source.scopes, let loaded = try? await load(), !Task.isCancelled else { return }
            scopes = loaded
            if !loaded.contains(where: { $0.id == scope }) { scope = source.agent }
        }
        .onChange(of: source.id) {
            scope = source.agent
            scopes = []
            editor = nil
        }
    }
}

public struct AgentMemoryScopePicker: View {
    let scopes: [AgentMemorySource.Scope]
    @Binding var scope: UUID

    public init(scopes: [AgentMemorySource.Scope], scope: Binding<UUID>) {
        self.scopes = scopes
        _scope = scope
    }

    public var body: some View {
        if scopes.count > 1 {
            AgentMemoryMenu(title: "Scope", value: scopes.first { $0.id == scope }?.name ?? "") {
                Picker("Scope", selection: $scope) {
                    ForEach(scopes) { Text($0.name).tag($0.id) }
                }
            }
            .accessibilityIdentifier("agent-memory-scope")
        } else {
            Text("Agent Memory").font(.subheadline.weight(.semibold)).lineLimit(1)
        }
    }
}

/// A picker for a narrow toolbar. The system's menu picker wraps a long value on iPhone.
struct AgentMemoryMenu<Options: View>: View {
    let title: LocalizedStringKey
    let value: String
    @ViewBuilder let options: () -> Options

    var body: some View {
        #if os(macOS)
        options().pickerStyle(.menu).labelsHidden().accessibilityLabel(title)
        #else
        Menu {
            options().pickerStyle(.inline).labelsHidden()
        } label: {
            HStack(spacing: 4) {
                Text(value).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down").imageScale(.small)
            }
        }
        .accessibilityLabel(title)
        .accessibilityValue(value)
        #endif
    }
}
