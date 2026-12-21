import SwiftUI

struct StudioTableEditor: View {
    let model: StudioServicesModel
    let version: String
    let onCreated: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var table = ""
    @State private var fields = [Field(name: "id", type: "INTEGER", primary: true), Field(name: "name")]
    @State private var error: String?
    @State private var saving = false

    private struct Field: Identifiable {
        let id = UUID()
        var name = ""
        var type = "TEXT"
        var primary = false
        var nullable = false

        var json: [String: Any] {
            ["name": name, "type": type, "primary": primary, "nullable": nullable && !primary]
        }
    }

    private var validation: String? {
        let names = fields.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        if names.contains("") { return "Give each column a name." }
        if Set(names).count != names.count { return "Column names must be unique." }
        if !fields.contains(where: \.primary) { return "Choose a primary key to make rows editable." }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Table name", text: $table, prompt: Text("Products"))
                Section {
                    ForEach($fields) { $field in
                        HStack {
                            TextField("Column name", text: $field.name, prompt: Text("Name"))
                                .labelsHidden().textFieldStyle(.roundedBorder)
                            Picker("Type", selection: $field.type) {
                                ForEach(["TEXT", "INTEGER", "REAL", "BLOB", "NUMERIC"], id: \.self) { Text($0) }
                            }.labelsHidden().frame(width: 112)
                            Toggle("Key", isOn: $field.primary)
                            Toggle("Nullable", isOn: $field.nullable)
                                .disabled(field.primary)
                                .onChange(of: field.primary) { if field.primary { field.nullable = false } }
                            Button("Remove Column", systemImage: "minus.circle", role: .destructive) {
                                fields.removeAll { $0.id == field.id }
                            }.labelStyle(.iconOnly).buttonStyle(.borderless).disabled(fields.count < 2)
                        }.toggleStyle(.checkbox)
                    }
                    Button("Add Column", systemImage: "plus") { fields.append(Field()) }
                } header: {
                    Text("Columns")
                } footer: {
                    Text("A single INTEGER primary key is filled in automatically. Multiple key columns form a composite key.")
                }
                if let issue = validation ?? error { Text(issue).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("New Table")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create", action: save)
                        .disabled(table.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || validation != nil)
                }
            }
        }
        .frame(minWidth: 520, idealWidth: 550, minHeight: 350, idealHeight: 420, maxHeight: .infinity)
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .overlay { if saving { ProgressView() } }
    }

    private func save() {
        saving = true
        Task {
            defer { saving = false }
            do {
                let name = table.trimmingCharacters(in: .whitespacesAndNewlines)
                _ = try await model.call("database.create", ["table": name, "columns": fields.map(\.json)], version: version)
                onCreated(name)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

struct StudioRowEditor: View {
    let model: StudioServicesModel
    let table: String
    let version: String
    let row: StudioRow?
    @Environment(\.dismiss) private var dismiss
    @State private var fields: [Field]
    @State private var error: String?
    @State private var saving = false
    @State private var deleting = false

    private struct Field: Identifiable {
        enum Mode { case value, null, useDefault }
        let column: StudioColumn
        var id: String { column.name }
        var text: String
        var mode: Mode

        init(_ column: StudioColumn, row: StudioRow?) {
            self.column = column
            let value = row?.values[column.name]
            text = StudioColumn.text(value)
            if row == nil && column.defaulted { mode = .useDefault }
            else if value is NSNull || (row == nil && column.nullable) { mode = .null }
            else { mode = .value }
        }

        func changed(from row: StudioRow?) -> Bool {
            guard let row else { return mode != .useDefault }
            let previous = Field(column, row: row)
            return mode != previous.mode || text != previous.text
        }

        var value: Any? {
            guard mode == .value else { return NSNull() }
            switch column.type.uppercased() {
            case "INTEGER", "INT":
                guard let number = Int64(text) else { return nil }
                return ["integer": String(number)]
            case "REAL", "FLOAT", "DOUBLE", "NUMERIC":
                guard let number = Double(text), number.isFinite else { return nil }
                return number
            case "BLOB":
                guard Data(base64Encoded: text) != nil else { return nil }
                return ["blob": text]
            default:
                return text
            }
        }
    }

    init(model: StudioServicesModel, table: String, version: String, columns: [StudioColumn], row: StudioRow?) {
        self.model = model
        self.table = table
        self.version = version
        self.row = row
        _fields = State(initialValue: columns.filter { !$0.generated }.map { Field($0, row: row) })
    }

    private var changes: [Field] { fields.filter { $0.changed(from: row) } }

    var body: some View {
        NavigationStack {
            Form {
                Section(table) {
                    ForEach($fields) { $field in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(field.id).fontWeight(.medium)
                                Text(field.column.type).font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                if field.column.nullable || (row == nil && field.column.defaulted) {
                                    Picker("Value", selection: $field.mode) {
                                        Text("Value").tag(Field.Mode.value)
                                        if field.column.nullable { Text("NULL").tag(Field.Mode.null) }
                                        if row == nil && field.column.defaulted { Text("Default").tag(Field.Mode.useDefault) }
                                    }.labelsHidden().pickerStyle(.segmented).fixedSize()
                                }
                            }
                            if field.mode == .value {
                                TextField(field.id, text: $field.text, prompt: Text(prompt(field)), axis: .vertical)
                                    .labelsHidden().lineLimit(1...5).textFieldStyle(.roundedBorder)
                                if field.changed(from: row), field.value == nil {
                                    Text("Enter a valid \(prompt(field)) for \(field.id).")
                                        .font(.caption).foregroundStyle(.red)
                                }
                            }
                        }.padding(.vertical, 4)
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
                if row != nil {
                    Button("Delete Row…", role: .destructive) { deleting = true }
                        .confirmationDialog("Delete this row from \(table)?", isPresented: $deleting, titleVisibility: .visible) {
                            Button("Delete Row", role: .destructive) { save(delete: true) }
                        }
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(row == nil ? "Add Row" : "Edit Row")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(changes.contains { $0.value == nil } || (row != nil && changes.isEmpty))
                }
            }
        }
        .frame(minWidth: 420, idealWidth: 460, minHeight: 350, idealHeight: 460, maxHeight: .infinity)
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .overlay { if saving { ProgressView() } }
    }

    private func prompt(_ field: Field) -> String {
        switch field.column.type.uppercased() {
        case "INTEGER", "INT": "whole number"
        case "REAL", "FLOAT", "DOUBLE", "NUMERIC": "number"
        case "BLOB": "base64 value"
        default: "Empty string"
        }
    }

    private func save(delete: Bool = false) {
        saving = true
        Task {
            defer { saving = false }
            var args: [String: Any] = ["table": table]
            if let row {
                args["id"] = row.key
                args["revision"] = row.revision
            }
            if !delete {
                var values: [String: Any] = [:]
                for field in changes { values[field.id] = field.value }
                args["values"] = values
            }
            let operation = delete ? "database.delete" : row == nil ? "database.insert" : "database.update"
            do {
                _ = try await model.call(operation, args, version: version)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
