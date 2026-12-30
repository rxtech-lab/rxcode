import RxCodeCore
import SwiftUI

struct AgentMemoryDocuments<Settings: View>: View {
    let source: AgentMemorySource
    let scopes: [AgentMemorySource.Scope]
    @Binding var scope: UUID
    let settings: Settings
    @State private var catalog: AgentMemoryCatalog?
    @State private var collection: String?
    @State private var records: [MemoryDatabaseRecord] = []
    @State private var nextPage: String?
    @State private var detail: AgentMemoryDocument?
    @State private var error: String?
    @State private var loading = true

    private var collections: [MemoryCollectionSummary] { catalog?.collections ?? [] }
    private func label(_ summary: MemoryCollectionSummary) -> String { "\(summary.name) (\(summary.count))" }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                AgentMemoryScopePicker(scopes: scopes, scope: $scope)
                if !collections.isEmpty {
                    AgentMemoryMenu(title: "Collection", value: collections.first { $0.name == collection }.map(label) ?? "") {
                        Picker("Collection", selection: $collection) {
                            ForEach(collections, id: \.name) { Text(label($0)).tag(Optional($0.name)) }
                        }
                    }
                    .accessibilityIdentifier("agent-memory-collection")
                }
                Spacer(minLength: 0)
                if let catalog { Text(catalog.activeStore).font(.callout).foregroundStyle(.secondary).lineLimit(1) }
                settings
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await loadCatalog() } }
                    .labelStyle(.iconOnly)
                    .disabled(loading)
            }
            .padding(12)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: scope) {
            records = []
            nextPage = nil
            await loadCatalog()
        }
        .task(id: collection) {
            if let collection { await loadRecords(collection) }
        }
        .sheet(item: $detail) { AgentMemoryDocumentSheet(document: $0) }
        .sensoryFeedback(.selection, trigger: detail?.id) { $1 != nil }
        .sensoryFeedback(.selection, trigger: collection) { $0 != nil && $1 != nil }
        .sensoryFeedback(.error, trigger: error) { $1 != nil }
    }

    @ViewBuilder private var content: some View {
        if let error {
            ContentUnavailableView {
                Label("Could Not Load Documents", systemImage: "exclamationmark.circle")
            } description: {
                Text(error)
            } actions: {
                Button("Retry") { Task { await loadCatalog() } }
            }
        } else if records.isEmpty {
            if loading {
                ProgressView()
            } else {
                ContentUnavailableView("No Documents Yet", systemImage: "doc.on.doc",
                    description: Text("Documents saved by this agent will appear here."))
            }
        } else {
            List {
                ForEach(records, id: \.id) { record in
                    Button { detail = AgentMemoryDocument(record: record) } label: {
                        HStack {
                            Label(record.id, systemImage: "doc.text")
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if let nextPage, let collection {
                    Button("Load More") { Task { await loadRecords(collection, after: nextPage) } }
                        .disabled(loading)
                }
            }
            .refreshable { await loadCatalog() }
        }
    }

    private func loadCatalog() async {
        let requested = scope
        loading = true
        error = nil
        do {
            let latest = try await source.perform(.collections, requested).catalog
            guard !Task.isCancelled, scope == requested else { return }
            catalog = latest
            let previous = collection
            if !collections.contains(where: { $0.name == collection }) { collection = collections.first?.name }
            if let collection {
                // Selecting another collection loads its records.
                if collection == previous { await loadRecords(collection) }
            } else {
                records = []
                nextPage = nil
                loading = false
            }
        } catch {
            guard !Task.isCancelled, scope == requested else { return }
            self.error = error.localizedDescription
            loading = false
        }
    }

    private func loadRecords(_ name: String, after token: String? = nil) async {
        let requested = scope
        loading = true
        error = nil
        do {
            let page = try await source.perform(.documents(collection: name, pageToken: token), requested).page
            guard !Task.isCancelled, collection == name, scope == requested else { return }
            records = (token == nil ? [] : records) + (page?.records ?? [])
            nextPage = page?.pageToken
            loading = false
        } catch {
            guard !Task.isCancelled, collection == name, scope == requested else { return }
            self.error = error.localizedDescription
            loading = false
        }
    }
}

private struct AgentMemoryDocument: Identifiable {
    let record: MemoryDatabaseRecord
    var id: String { record.id }

    var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(record.document)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}

private struct AgentMemoryDocumentSheet: View {
    @Environment(\.dismiss) private var dismiss
    let document: AgentMemoryDocument
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(document.json)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .navigationTitle(document.id)
            .toolbar {
                ToolbarItem {
                    Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                        #if os(macOS)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(document.json, forType: .string)
                        #else
                        UIPasteboard.general.string = document.json
                        #endif
                        copied = true
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        }
        .sensoryFeedback(.success, trigger: copied) { $1 }
        .runtimeSize()
    }
}
