import CryptoKit
import Foundation
import SQLite3

/// The Studio service serializes these operations for each environment. No connection
/// survives a call, so replacing the database never leaves a reader on the old file.
nonisolated struct StudioDatabase {
    let directory: URL
    private var working: URL { directory.appending(path: "database.sqlite") }
    private var baseline: URL { directory.appending(path: "baseline.sqlite") }

    func perform(_ op: String, _ args: [String: Any] = [:]) throws -> Any {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        switch op {
        case "database.import":
            guard let path = args["path"] as? String, path.hasPrefix("/"), !path.contains("\0") else {
                throw databaseIssue("Choose a local SQLite database.")
            }
            let source = URL(fileURLWithPath: path)
            guard source.resolvingSymlinksInPath() != working.resolvingSymlinksInPath() else {
                throw databaseIssue("Choose a database other than this plan’s working copy.")
            }
            try snapshot(from: source, to: working)
        case "database.baseline":
            // A new SQLite file remains zero bytes until the first schema change.
            let empty = try !FileManager.default.fileExists(atPath: working.path)
                || working.resourceValues(forKeys: [.fileSizeKey]).fileSize == 0
            try snapshot(from: empty ? nil : working, to: baseline)
        case "database.reset":
            try seedVerification(in: directory)
        default:
            let db = try Connection(working)
            if op == "database.tables" {
                return try db.tables().map { ["name": $0.name, "readOnly": $0.readOnly] as [String: Any] }
            }
            guard let name = args["table"] as? String else { throw databaseIssue("Select a table.") }
            if op == "database.create" {
                try db.create(name, columns: args["columns"] as? [[String: Any]] ?? [])
            } else {
                guard let table = try db.tables(named: name).first else {
                    throw databaseIssue("This table no longer exists. Reload the database.")
                }
                if op == "database.rows" { return try db.page(table, args) }
                try db.write(op, table, args)
            }
        }
        return ["changed": 1]
    }

    func seedVerification(in destination: URL) throws {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        // Only a genuinely absent baseline means "reset to empty". Permission and
        // corruption errors must leave the working copy intact.
        let source: URL?
        do {
            _ = try FileManager.default.attributesOfItem(atPath: baseline.path)
            source = baseline
        } catch CocoaError.fileReadNoSuchFile {
            source = nil
        }
        try snapshot(from: source, to: StudioDatabase(directory: destination).working)
    }

    private func snapshot(from source: URL?, to destination: URL) throws {
        let stage = destination.deletingLastPathComponent().appending(path: "\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: stage) }
        do {
            let target = try Connection(stage)
            if let source {
                guard try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 > 0 else {
                    throw databaseIssue("The SQLite file is empty. Choose a readable database.")
                }
                // SQLite's backup API includes committed changes still in the source WAL.
                let original = try Connection(source, readOnly: true)
                guard let backup = sqlite3_backup_init(target.handle, "main", original.handle, "main") else {
                    throw target.failure()
                }
                let status = sqlite3_backup_step(backup, -1)
                let finish = sqlite3_backup_finish(backup)
                guard status == SQLITE_DONE, finish == SQLITE_OK else { throw target.failure() }
            } else {
                try target.execute("PRAGMA user_version = 0")
            }
            guard try target.query("PRAGMA journal_mode = DELETE").first?.first as? String == "delete",
                  try target.query("PRAGMA quick_check(1)").first?.first as? String == "ok" else {
                throw databaseIssue("SQLite validation failed. The original database has been kept.")
            }
            _ = try target.tables()
        }
        // Staging alongside the destination makes the final rename atomic. A stale
        // rollback journal must never be applied to the new database.
        for suffix in ["-wal", "-shm", "-journal"] where FileManager.default.fileExists(atPath: destination.path + suffix) {
            throw databaseIssue("The database has an active journal. Close other connections and reload it.")
        }
        guard rename(stage.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

private nonisolated func databaseIssue(_ message: String, code: String = "database") -> StudioServiceError {
    StudioServiceError(message, code: code)
}

private nonisolated struct Column {
    let name: String
    let type: String
    let nullable: Bool
    let primary: Bool
    let generated: Bool
    let defaulted: Bool

    var json: [String: Any] {
        ["name": name, "type": type, "nullable": nullable, "primary": primary,
         "generated": generated, "defaulted": defaulted]
    }
}

private nonisolated struct Relation {
    let name: String
    let columns: [Column]
    let ordinary: Bool
    var primary: [Column] { columns.filter(\.primary) }
    // A hidden rowid can be shadowed or reassigned by SQLite. Only an explicit,
    // non-null primary key (including an INTEGER PRIMARY KEY alias) is editable.
    var readOnly: Bool { !ordinary || primary.isEmpty || primary.contains(where: \.nullable) }
}

private nonisolated func quoted(_ name: String) -> String {
    "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
}

private nonisolated final class Connection {
    let handle: OpaquePointer

    init(_ file: URL, readOnly: Bool = false) throws {
        var pointer: OpaquePointer?
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        guard sqlite3_open_v2(file.path, &pointer, flags, nil) == SQLITE_OK, let pointer else {
            sqlite3_close(pointer)
            throw databaseIssue("Cannot open this SQLite database. Check its permissions and try again.")
        }
        handle = pointer
        sqlite3_busy_timeout(handle, 1_500)
        try execute("PRAGMA trusted_schema = OFF")
        try execute("PRAGMA foreign_keys = ON")
    }

    deinit { sqlite3_close(handle) }

    func failure() -> StudioServiceError {
        // Imported triggers can supply arbitrary SQLite messages. Only forward
        // known diagnostics to the preview, never the file path or raw error.
        switch sqlite3_errcode(handle) {
        case SQLITE_BUSY, SQLITE_LOCKED:
            return databaseIssue("The database is locked. Close the other writer and retry.", code: "locked")
        case SQLITE_CONSTRAINT:
            return databaseIssue("A database constraint failed. Check required fields, unique keys and references.", code: "constraint")
        case SQLITE_CORRUPT, SQLITE_NOTADB:
            return databaseIssue("This file is not a readable SQLite database. The original copy has been kept.")
        case SQLITE_MISMATCH:
            return databaseIssue("A field has the wrong type. Check the column types and try again.")
        default:
            return databaseIssue("SQLite could not complete the operation. Check the table definition and file permissions.")
        }
    }

    func execute(_ sql: String, _ values: [Any] = []) throws {
        _ = try query(sql, values)
    }

    func query(_ sql: String, _ values: [Any] = []) throws -> [[Any]] {
        var pointer: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &pointer, nil) == SQLITE_OK, let statement = pointer else {
            throw failure()
        }
        defer { sqlite3_finalize(statement) }
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let status: Int32
            if value is NSNull {
                status = sqlite3_bind_null(statement, index)
            } else if let text = value as? String {
                status = sqlite3_bind_text(statement, index, text, Int32(text.utf8.count), copy)
            } else if let tagged = value as? [String: String], let raw = tagged["blob"], let data = Data(base64Encoded: raw) {
                status = data.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), copy) }
            } else if let tagged = value as? [String: String], let raw = tagged["integer"], let integer = Int64(raw) {
                status = sqlite3_bind_int64(statement, index, integer)
            } else if let integer = value as? Int64 {
                status = sqlite3_bind_int64(statement, index, integer)
            } else if let number = value as? NSNumber, number.doubleValue.isFinite {
                status = sqlite3_bind_double(statement, index, number.doubleValue)
            } else {
                throw databaseIssue("Enter a string, number, null, or base64 blob.")
            }
            guard status == SQLITE_OK else { throw failure() }
        }
        var rows: [[Any]] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                rows.append(try (0..<sqlite3_column_count(statement)).map { try value(statement, $0) })
            case SQLITE_DONE:
                return rows
            default:
                throw failure()
            }
        }
    }

    private func value(_ statement: OpaquePointer, _ index: Int32) throws -> Any {
        switch sqlite3_column_type(statement, index) {
        case SQLITE_INTEGER:
            let number = sqlite3_column_int64(statement, index)
            if number.magnitude > 9_007_199_254_740_991 { return ["integer": String(number)] }
            return number
        case SQLITE_FLOAT:
            let number = sqlite3_column_double(statement, index)
            guard number.isFinite else { throw databaseIssue("The table contains a non-finite number.") }
            return number
        case SQLITE_TEXT:
            guard let bytes = sqlite3_column_text(statement, index),
                  let value = String(bytes: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, index))),
                                     encoding: .utf8) else { throw databaseIssue("The table contains invalid UTF-8 text.") }
            return value
        case SQLITE_BLOB:
            guard let bytes = sqlite3_column_blob(statement, index) else { return ["blob": ""] }
            return ["blob": Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, index))).base64EncodedString()]
        default:
            return NSNull()
        }
    }
}

private nonisolated extension Connection {
    func tables(named name: String? = nil) throws -> [Relation] {
        var tables: [Relation] = []
        for row in try query("PRAGMA main.table_list") {
            guard let table = row[1] as? String, !table.lowercased().hasPrefix("sqlite_"),
                  name == nil || table == name, row[2] as? String != "shadow" else { continue }
            let info = try query("PRAGMA main.table_xinfo(\(quoted(table)))")
            let keys = info.filter { $0[5] as? Int64 != 0 }
            var autoKey = false
            if keys.count == 1, (keys[0][2] as? String)?.uppercased() == "INTEGER" {
                // An INTEGER PRIMARY KEY DESC with its own index is not a rowid alias.
                autoKey = try !query("PRAGMA main.index_list(\(quoted(table)))").contains { $0[3] as? String == "pk" }
            }
            let columns = info.compactMap { field -> Column? in
                guard let fieldName = field[1] as? String, field[6] as? Int64 != 1 else { return nil }
                let primary = field[5] as? Int64 != 0
                let automatic = primary && autoKey
                return Column(name: fieldName, type: field[2] as? String ?? "",
                              nullable: !automatic && field[3] as? Int64 == 0, primary: primary,
                              generated: field[6] as? Int64 != 0, defaulted: automatic || !(field[4] is NSNull))
            }
            tables.append(Relation(name: table, columns: columns, ordinary: row[2] as? String == "table"))
        }
        return tables.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func create(_ table: String, columns: [[String: Any]]) throws {
        guard !table.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !table.contains("\0"),
              !columns.isEmpty else { throw databaseIssue("Enter a table name and at least one column.") }
        var names = Set<String>()
        var keys: [String] = []
        var definitions = try columns.map { column -> String in
            guard let name = column["name"] as? String,
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !name.contains("\0"),
                  names.insert(name.lowercased()).inserted else {
                throw databaseIssue("Each column needs a unique name.")
            }
            guard let type = (column["type"] as? String)?.uppercased(),
                  ["TEXT", "INTEGER", "REAL", "BLOB", "NUMERIC"].contains(type) else {
                throw databaseIssue("Choose a supported type for \(name).")
            }
            let primary = column["primary"] as? Bool == true
            if primary { keys.append(quoted(name)) }
            let required = primary || column["nullable"] as? Bool == false
            return "\(quoted(name)) \(type)" + (required ? " NOT NULL" : "")
        }
        if !keys.isEmpty { definitions.append("PRIMARY KEY (\(keys.joined(separator: ", ")))") }
        try execute("CREATE TABLE \(quoted(table)) (\(definitions.joined(separator: ", ")))")
    }

    func page(_ table: Relation, _ args: [String: Any]) throws -> [String: Any] {
        let limit = min(max(args["limit"] as? Int ?? 50, 1), 200)
        let offset = max(args["offset"] as? Int ?? 0, 0)
        let order = table.primary.map { quoted($0.name) }.joined(separator: ", ")
        let sort = order.isEmpty ? "" : " ORDER BY \(order)"
        let result = try query("SELECT * FROM \(quoted(table.name))\(sort) LIMIT ? OFFSET ?", [limit + 1, offset])
        let rows = try result.prefix(limit).map { try record(table, $0) }
        return ["columns": table.columns.map(\.json), "readOnly": table.readOnly,
                "rows": rows, "hasMore": result.count > limit]
    }

    private func record(_ table: Relation, _ row: [Any]) throws -> [String: Any] {
        var values: [String: Any] = [:]
        var id: [String: Any] = [:]
        for (column, value) in zip(table.columns, row) {
            values[column.name] = value
            if column.primary { id[column.name] = value }
        }
        let data = try JSONSerialization.data(withJSONObject: values, options: .sortedKeys)
        let revision = Data(SHA256.hash(data: data)).base64EncodedString()
        let identifier: Any = table.readOnly ? NSNull() as Any : id
        return ["id": identifier, "values": values, "revision": revision]
    }

    func write(_ op: String, _ table: Relation, _ args: [String: Any]) throws {
        guard !table.readOnly else { throw databaseIssue("This table or view has no editable primary key.") }
        let name = quoted(table.name)
        guard let values = op == "database.delete" ? [:] : args["values"] as? [String: Any] else {
            throw databaseIssue("Provide row values keyed by column name.")
        }
        for (field, value) in values {
            guard let column = table.columns.first(where: { $0.name == field }), !column.generated else {
                throw databaseIssue("The field \(field) is missing or generated.")
            }
            guard !(value is NSNull) || column.nullable else { throw databaseIssue("\(field) cannot be NULL.") }
        }
        let fields = values.keys.sorted()
        let bindings = fields.compactMap { values[$0] }
        try execute("BEGIN IMMEDIATE")
        do {
            switch op {
            case "database.insert":
                if let missing = table.columns.first(where: { !$0.generated && !$0.nullable && !$0.defaulted && values[$0.name] == nil }) {
                    throw databaseIssue("Enter a value for \(missing.name).")
                }
                if fields.isEmpty {
                    try execute("INSERT INTO \(name) DEFAULT VALUES")
                } else {
                    let columns = fields.map(quoted).joined(separator: ", ")
                    let placeholders = fields.map { _ in "?" }.joined(separator: ", ")
                    try execute("INSERT INTO \(name) (\(columns)) VALUES (\(placeholders))", bindings)
                }
            case "database.update", "database.delete":
                let filter = table.primary.map { "\(quoted($0.name)) = ?" }.joined(separator: " AND ")
                let id = args["id"] as? [String: Any] ?? [:]
                let key = table.primary.compactMap { id[$0.name] }
                guard key.count == table.primary.count, let revision = args["revision"] as? String,
                      let current = try query("SELECT * FROM \(name) WHERE \(filter)", key).first,
                      try record(table, current)["revision"] as? String == revision else {
                    throw databaseIssue("This row changed or was deleted. Reload it before saving.", code: "conflict")
                }
                if op == "database.delete" {
                    try execute("DELETE FROM \(name) WHERE \(filter)", key)
                } else {
                    guard !fields.isEmpty else { throw databaseIssue("Choose a field to update.") }
                    let assignments = fields.map { "\(quoted($0)) = ?" }.joined(separator: ", ")
                    try execute("UPDATE \(name) SET \(assignments) WHERE \(filter)", bindings + key)
                }
            default:
                throw databaseIssue("Unknown database operation.")
            }
            guard sqlite3_changes(handle) == 1 else { throw databaseIssue("The row could not be saved.") }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }
}
