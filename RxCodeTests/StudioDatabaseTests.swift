import SQLite3
import XCTest
@testable import RxCode

final class StudioDatabaseTests: XCTestCase {
    private typealias Object = [String: Any]

    private func database() throws -> StudioDatabase {
        let directory = FileManager.default.temporaryDirectory.appending(path: "studio-database-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return StudioDatabase(directory: directory)
    }

    private func create(_ db: StudioDatabase, table: String = "items") throws {
        _ = try db.perform("database.create", ["table": table, "columns": [
            ["name": "id", "type": "INTEGER", "primary": true],
            ["name": "value", "type": "TEXT", "nullable": true],
            ["name": "payload", "type": "BLOB", "nullable": true]
        ]])
    }

    private func rows(_ db: StudioDatabase, _ table: String = "items") throws -> [Object] {
        let page = try XCTUnwrap(db.perform("database.rows", ["table": table]) as? Object)
        return try XCTUnwrap(page["rows"] as? [Object])
    }

    private func values(_ db: StudioDatabase, _ table: String = "items") throws -> [Object] {
        try rows(db, table).map { try XCTUnwrap($0["values"] as? Object) }
    }

    func testRowsPreserveNullEmptyTextBlobsAndLargeKeysAndRejectConflicts() throws {
        let db = try database()
        let name = "order \"draft\""
        try create(db, table: name)
        let key = ["integer": "9223372036854775807"]
        _ = try db.perform("database.insert", ["table": name, "values": ["value": "", "payload": ["blob": ""]] as Object])
        _ = try db.perform("database.insert", ["table": name, "values": ["id": key, "value": NSNull()] as Object])
        let reopened = StudioDatabase(directory: db.directory)
        let data = try values(reopened, name)
        XCTAssertEqual(data.count, 2)
        XCTAssertEqual(data[0]["value"] as? String, "")
        XCTAssertEqual(data[0]["payload"] as? [String: String], ["blob": ""])
        XCTAssertEqual(data[1]["id"] as? [String: String], key)
        XCTAssertTrue(data[1]["value"] is NSNull)
        var row = try XCTUnwrap(rows(db, name).last)
        row["table"] = name
        row["values"] = ["value": "saved\0text"]
        _ = try reopened.perform("database.update", row)
        XCTAssertEqual(try values(db, name).last?["value"] as? String, "saved\0text")
        XCTAssertThrowsError(try db.perform("database.update", row))
        XCTAssertThrowsError(try db.perform("database.delete", row))
        row = try XCTUnwrap(rows(db, name).last)
        row["table"] = name
        _ = try db.perform("database.delete", row)
        XCTAssertEqual(try rows(db, name).count, 1)
        XCTAssertThrowsError(try db.perform("database.insert", ["table": name, "values": ["missing": "x"]]))
    }

    func testWALSnapshotIsIndependentAndReadOnlyRelationsRejectMutations() throws {
        let db = try database()
        let source = db.directory.appending(path: "source.sqlite")
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(source.path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        let sql = """
            PRAGMA journal_mode = WAL;
            PRAGMA wal_autocheckpoint = 0;
            CREATE TABLE items (a TEXT, b TEXT, value TEXT, PRIMARY KEY (a,b)) WITHOUT ROWID;
            CREATE VIEW summary AS SELECT * FROM items;
            CREATE TABLE unkeyed (name TEXT);
            CREATE TABLE nullable_key (name TEXT PRIMARY KEY);
            INSERT INTO items VALUES ('a', 'b', 'committed');
            BEGIN;
            INSERT INTO items VALUES ('x', 'y', 'uncommitted');
            """
        XCTAssertEqual(sqlite3_exec(connection, sql, nil, nil, nil), SQLITE_OK)
        _ = try db.perform("database.import", ["path": source.path])
        XCTAssertEqual(try values(db).compactMap { $0["value"] as? String }, ["committed"])
        for table in ["summary", "unkeyed", "nullable_key"] {
            let page = try XCTUnwrap(db.perform("database.rows", ["table": table]) as? Object)
            XCTAssertEqual(page["readOnly"] as? Bool, true)
            XCTAssertThrowsError(try db.perform("database.insert", ["table": table, "values": [:]]))
        }
        var row = try XCTUnwrap(rows(db).first)
        row["table"] = "items"
        row["values"] = ["value": "Studio edit"]
        _ = try db.perform("database.update", row)
        XCTAssertEqual(sqlite3_exec(connection, "COMMIT", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(try values(db).compactMap { $0["value"] as? String }, ["Studio edit"])
        _ = try db.perform("database.import", ["path": source.path])
        XCTAssertEqual(try values(db).compactMap { $0["value"] as? String }, ["committed", "uncommitted"])
    }

    func testResetAndVerificationUseBaselineAndRejectDamagedCopies() throws {
        let db = try database()
        try create(db)
        _ = try db.perform("database.insert", ["table": "items", "values": ["value": "baseline"]])
        _ = try db.perform("database.baseline")
        _ = try db.perform("database.insert", ["table": "items", "values": ["value": "working"]])
        let verification = try database()
        try db.seedVerification(in: verification.directory)
        XCTAssertEqual(try values(verification).compactMap { $0["value"] as? String }, ["baseline"])
        _ = try verification.perform("database.reset")
        XCTAssertEqual(try (verification.perform("database.tables") as? [Object])?.count, 0)
        XCTAssertEqual(try rows(db).count, 2)
        _ = try db.perform("database.reset")
        XCTAssertEqual(try values(db).compactMap { $0["value"] as? String }, ["baseline"])
        let invalid = db.directory.appending(path: "baseline.sqlite")
        try Data("corrupt".utf8).write(to: invalid)
        XCTAssertThrowsError(try db.perform("database.reset"))
        XCTAssertThrowsError(try db.perform("database.import", ["path": invalid.path]))
        XCTAssertEqual(try values(db).compactMap { $0["value"] as? String }, ["baseline"])
    }
}
