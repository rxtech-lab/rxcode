import RxCodeCore
import SwiftUI

struct CacheDraft: Identifiable {
    let id = UUID()
    let version: String
    var editing = false
    var key = ""
    var type = "string"
    var value = ""
    var expiry = ""
    var originalExpiry = ""
    var expiresAt: Date?

    init(version: String) { self.version = version }

    init(version: String, entry: [String: Any]) throws {
        self.version = version
        editing = true
        key = entry["key"] as? String ?? ""
        type = entry["type"] as? String ?? ""
        if let text = entry["value"] as? String {
            value = text
        } else if let collection = entry["value"] {
            let json = try JSONSerialization.data(withJSONObject: collection, options: [.prettyPrinted, .sortedKeys])
            value = String(decoding: json, as: UTF8.self)
        }
        if let milliseconds = entry["ttl"] as? Int, milliseconds >= 0 {
            expiresAt = Date().addingTimeInterval(Double(milliseconds) / 1000)
            expiry = String(milliseconds)
            originalExpiry = expiry
        }
    }

    var readOnly: Bool { !StudioCacheClient.types.contains(type) }
    var hint: String {
        switch type {
        case "hash": "JSON object with string values, such as {\"name\": \"Ava\"}"
        case "list", "set": "JSON array of strings, such as [\"apple\", \"pear\"]"
        case "zset": "JSON object with numeric scores, such as {\"apple\": 2.5}"
        default: "Plain text"
        }
    }

    func payload() throws -> [String: Any] {
        var ttl = -1
        if let expiresAt, expiry == originalExpiry {
            ttl = Int(expiresAt.timeIntervalSinceNow * 1000)
            guard ttl > 0 else { throw DesignFormatError("This key expired. Create a new key to continue.") }
        } else if !expiry.isEmpty {
            guard let time = Int(expiry), time > 0 else { throw DesignFormatError("Enter positive milliseconds or leave expiry blank.") }
            ttl = time
        }
        var arguments: [String: Any] = ["key": key, "type": type, "ttl": ttl, "condition": editing ? "exists" : "missing"]
        if type == "string" { arguments["value"] = value }
        else {
            guard let collection = try? JSONSerialization.jsonObject(with: Data(value.utf8)) else {
                throw DesignFormatError("Invalid JSON. \(hint)")
            }
            arguments["value"] = collection
        }
        return arguments
    }
}

struct CacheEditor: View {
    @Environment(\.dismiss) private var dismiss
    let model: StudioServicesModel
    @State var draft: CacheDraft
    @State private var error = ""
    @State private var confirmingDelete = false
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                TextField("Key", text: $draft.key).disabled(draft.editing)
                if draft.readOnly {
                    LabeledContent("Type", value: draft.type)
                    Label("This type is read-only.", systemImage: "lock")
                } else {
                    Picker("Type", selection: $draft.type) {
                        ForEach(StudioCacheClient.types, id: \.self) { type in
                            Text(type == "zset" ? "Sorted set" : type.capitalized).tag(type)
                        }
                    }
                    Section("Value") {
                        Text(draft.hint).font(.caption).foregroundStyle(.secondary)
                        TextEditor(text: $draft.value).font(.system(.body, design: .monospaced))
                            .frame(minHeight: 120)
                    }
                    Section {
                        TextField("Expires after (ms)", text: $draft.expiry, prompt: Text("No expiry"))
                        if let date = draft.expiresAt {
                            TimelineView(.periodic(from: .now, by: 1)) { context in
                                let seconds = Int(ceil(date.timeIntervalSince(context.date)))
                                if seconds > 0 { Text("Current key expires in \(seconds) seconds.").foregroundStyle(.secondary) }
                                else { Text("This key expired. Create a new key to continue.").foregroundStyle(.orange) }
                            }
                        }
                    }
                    if draft.editing {
                        Button("Delete Key…", role: .destructive) { confirmingDelete = true }
                    }
                }
                if !error.isEmpty { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(draft.readOnly ? "Cache Key" : draft.editing ? "Edit Key" : "Add Key")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(draft.readOnly ? "Done" : "Cancel") { dismiss() } }
                if !draft.readOnly {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") { commit() }
                            .buttonStyle(.borderedProminent).disabled(draft.key.isEmpty)
                    }
                }
            }
            .alert("Delete “\(draft.key)”?", isPresented: $confirmingDelete) {
                Button("Delete Key", role: .destructive) { commit(delete: true) }
                Button("Cancel", role: .cancel) {}
            } message: { Text("This removes the key and its value from this plan’s cache.") }
        }
        .frame(minWidth: 440, minHeight: 510, maxHeight: .infinity)
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .overlay { if busy { ProgressView().padding().glassEffect() } }
    }

    private func commit(delete: Bool = false) {
        busy = true
        Task {
            defer { busy = false }
            do {
                let args = try delete ? ["key": draft.key, "condition": "exists"] : draft.payload()
                try await model.call(delete ? "cache.delete" : "cache.set", args, version: draft.version)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
