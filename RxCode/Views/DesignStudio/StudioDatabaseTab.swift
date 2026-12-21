import SwiftUI
import UniformTypeIdentifiers

struct StudioDatabaseTab: View {
    let model: StudioServicesModel
    @State private var tables: [String] = []
    @State private var selection = ""
    @State private var loadedTable = ""
    @State private var loadedVersion = ""
    @State private var columns: [StudioColumn] = []
    @State private var rows: [StudioRow] = []
    @State private var readOnly = true
    @State private var hasMore = false
    @State private var offset = 0
    @State private var sheet: Editor?
    @State private var importing = false
    @State private var confirmation: Confirmation?
    @State private var busy = false
    @State private var failure: String?
    @State private var reload = 0

    private let pageSize = 25

    private struct Editor: Identifiable {
        let id = UUID()
        let version: String
        let table: String?
        var columns: [StudioColumn] = []
        var row: StudioRow?
    }

    private struct Confirmation: Identifiable {
        let id = UUID()
        let title: String
        let message: String
        let operation: String
        let version: String
        var source: URL?
    }

    private struct Page: Equatable {
        let table: String
        let offset: Int
        let revision: Int
        let reload: Int
    }

    var body: some View {
        VStack(spacing: 0) {
            tableList
            Divider()
            if !selection.isEmpty {
                if selection == loadedTable {
                    records
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ContentUnavailableView {
                    Label("No tables", systemImage: "tablecells")
                } description: {
                    Text("Create a table or import a copy of a SQLite database.")
                } actions: {
                    createTable
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            footer
        }
        .disabled(busy)
        .overlay { if busy { ProgressView().padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)) } }
        .task(id: Page(table: selection, offset: offset, revision: model.revision, reload: reload)) { await refresh() }
        .sheet(item: $sheet) { editor in
            if let table = editor.table {
                StudioRowEditor(model: model, table: table, version: editor.version, columns: editor.columns, row: editor.row)
            } else {
                StudioTableEditor(model: model, version: editor.version) { name in
                    offset = 0
                    selection = name
                }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            do {
                let url = try result.get()
                confirmation = Confirmation(
                    title: "Import Database",
                    message: "Replace this plan’s database with an independent copy of \(url.lastPathComponent)? The source and reset baseline will stay unchanged.",
                    operation: "database.import", version: loadedVersion, source: url
                )
            } catch { failure = error.localizedDescription }
        }
        .alert(item: $confirmation) { action in
            Alert(title: Text(action.title + "?"), message: Text(action.message),
                  primaryButton: .destructive(Text(action.title)) { apply(action) }, secondaryButton: .cancel())
        }
        .alert("Database Error", isPresented: .init(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("Reload") { reload += 1 }
            Button("OK", role: .cancel) {}
        } message: { Text(failure ?? "") }
    }

    private var createTable: some View {
        Button("New Table", systemImage: "plus") {
            sheet = Editor(version: loadedVersion, table: nil)
        }
        .disabled(loadedVersion.isEmpty)
        .accessibilityIdentifier("studio-database-create")
    }

    private var tableList: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Tables").font(.headline)
                Spacer()
                if !tables.isEmpty { createTable }
                Button("Import…", systemImage: "square.and.arrow.down") { importing = true }
            }
            .controlSize(.small)
            if !tables.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(tables, id: \.self) { name in
                            Button {
                                offset = 0
                                selection = name
                            } label: {
                                Label(name, systemImage: "tablecells")
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 8).frame(height: 26)
                                    .background(selection == name ? Color.accentColor.opacity(0.15) : .clear,
                                                in: RoundedRectangle(cornerRadius: 6))
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                }
                .frame(height: CGFloat(min(tables.count, 3)) * 28)
            }
        }.padding(12)
    }

    private var records: some View {
        VStack(spacing: 0) {
            HStack {
                Text(selection).font(.headline).lineLimit(1)
                Spacer()
                if readOnly {
                    Label("Read-only", systemImage: "lock").foregroundStyle(.secondary)
                        .help("Views and tables without a reliable primary key are read-only.")
                } else {
                    Button("Add Row", systemImage: "plus") { edit(nil) }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("studio-database-add-row")
                }
            }.controlSize(.small).padding(12)
            ScrollView([.horizontal, .vertical]) {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    Section {
                        ForEach(rows) { row in
                            HStack(spacing: 0) {
                                if !readOnly {
                                    Button("Edit Row", systemImage: "pencil") { edit(row) }
                                        .labelStyle(.iconOnly).buttonStyle(.borderless).frame(width: 36)
                                }
                                ForEach(columns) { column in
                                    cell(row.values[column.name], column)
                                }
                            }
                            .frame(height: 30)
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) { if !readOnly { edit(row) } }
                            Divider()
                        }
                    } header: {
                        HStack(spacing: 0) {
                            if !readOnly { Color.clear.frame(width: 36) }
                            ForEach(columns) { column in
                                HStack(spacing: 4) {
                                    if column.primary { Image(systemName: "key.fill") }
                                    Text(column.name).lineLimit(1)
                                }.font(.caption.bold()).frame(width: column.width, alignment: .leading)
                            }
                        }
                        .frame(height: 28)
                        .background(.regularMaterial)
                    }
                }
                .padding(.horizontal, 10)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .overlay {
                if rows.isEmpty {
                    ContentUnavailableView("No rows", systemImage: "rectangle.split.3x1")
                        .frame(maxWidth: .infinity, maxHeight: .infinity).padding(.top, 28)
                }
            }
            if offset > 0 || hasMore {
                HStack {
                    Button("Previous", systemImage: "chevron.left") { offset -= pageSize }.disabled(offset == 0)
                    Spacer()
                    Text("Rows \(offset + 1)–\(offset + rows.count)").font(.caption).monospacedDigit()
                    Spacer()
                    Button("Next", systemImage: "chevron.right") { offset += pageSize }.disabled(!hasMore)
                }.controlSize(.small).padding(10)
            }
        }
    }

    private func cell(_ value: Any?, _ column: StudioColumn) -> some View {
        let isNull = value is NSNull
        let display = StudioColumn.text(value)
        let label = isNull ? "NULL" : display.isEmpty ? "\"\"" : display
        return Text(verbatim: label)
            .font(.system(.callout, design: .monospaced))
            .foregroundStyle(isNull || display.isEmpty ? .secondary : .primary)
            .lineLimit(1).help(label)
            .frame(width: column.width - 8, alignment: .leading).padding(.trailing, 8)
    }

    private var footer: some View {
        HStack {
            Button("Save Baseline") {
                confirmation = .init(title: "Save Baseline", message: "Replace the database reset baseline with the current tables and rows? Verification will start from this copy.",
                                     operation: "database.baseline", version: loadedVersion)
            }
            Spacer()
            Button("Reset Database", role: .destructive) {
                confirmation = .init(title: "Reset Database", message: "Restore this plan’s tables and rows to the saved baseline, or an empty database if no baseline exists. Changes since the baseline will be lost.",
                                     operation: "database.reset", version: loadedVersion)
            }
        }
        .disabled(loadedVersion.isEmpty)
        .controlSize(.small).padding(12)
    }

    private func edit(_ row: StudioRow?) {
        sheet = Editor(version: loadedVersion, table: selection, columns: columns, row: row)
    }

    private func refresh() async {
        let version = model.version("database")
        do {
            let response = try await model.call("database.tables", version: version)
            try Task.checkCancellation()
            tables = (response as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            if !tables.contains(selection) {
                rows = []
                columns = []
                loadedTable = ""
                selection = tables.first ?? ""
                offset = 0
                loadedVersion = version
                return
            }
            let page = try await model.call("database.rows", ["table": selection, "offset": offset, "limit": pageSize],
                                            version: version) as? [String: Any]
            try Task.checkCancellation()
            columns = (page?["columns"] as? [[String: Any]] ?? []).compactMap(StudioColumn.init)
            rows = (page?["rows"] as? [[String: Any]] ?? []).map(StudioRow.init)
            readOnly = page?["readOnly"] as? Bool ?? true
            hasMore = page?["hasMore"] as? Bool ?? false
            loadedVersion = version
            loadedTable = selection
            if rows.isEmpty && offset > 0 { offset = 0 }
        } catch {
            guard !Task.isCancelled else { return }
            if loadedVersion.isEmpty { loadedVersion = version }
            failure = error.localizedDescription
        }
    }

    private func apply(_ action: Confirmation) {
        busy = true
        Task {
            defer { busy = false }
            let scoped = action.source?.startAccessingSecurityScopedResource() == true
            defer { if scoped { action.source?.stopAccessingSecurityScopedResource() } }
            do {
                let args = action.source.map { ["path": $0.path] } ?? [:]
                _ = try await model.call(action.operation, args, version: action.version) { failure = $0 }
                if action.operation != "database.baseline" { offset = 0 }
            } catch { failure = error.localizedDescription }
        }
    }
}

struct StudioRow: Identifiable {
    let id = UUID()
    let key: [String: Any]
    let revision: String
    let values: [String: Any]

    init(_ row: [String: Any]) {
        key = row["id"] as? [String: Any] ?? [:]
        revision = row["revision"] as? String ?? ""
        values = row["values"] as? [String: Any] ?? [:]
    }
}

struct StudioColumn: Identifiable {
    let name: String
    let type: String
    let primary: Bool
    let nullable: Bool
    let generated: Bool
    let defaulted: Bool
    var id: String { name }
    var width: CGFloat { primary && type == "INTEGER" ? 72 : 150 }

    init?(_ column: [String: Any]) {
        guard let name = column["name"] as? String else { return nil }
        self.name = name
        type = column["type"] as? String ?? ""
        primary = column["primary"] as? Bool ?? false
        nullable = column["nullable"] as? Bool ?? false
        generated = column["generated"] as? Bool ?? false
        defaulted = column["defaulted"] as? Bool ?? false
    }

    static func text(_ value: Any?) -> String {
        if let tagged = value as? [String: String] { return tagged["blob"] ?? tagged["integer"] ?? "" }
        guard let value, !(value is NSNull) else { return "" }
        return String(describing: value)
    }
}
