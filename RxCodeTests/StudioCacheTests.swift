import Foundation
import XCTest
@testable import RxCode

@MainActor
final class StudioCacheTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func status(_ cache: StudioCache) throws -> [String: Any] {
        try XCTUnwrap(cache.perform("cache.status", [:]) as? [String: Any])
    }

    private func wait(_ cache: StudioCache, for phase: String) async throws {
        for _ in 0..<100 {
            if try status(cache)["phase"] as? String == phase { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Expected \(phase), received \(try status(cache))")
    }

    func testChecksumFailureCancellationAndLocalSelection() async throws {
        let directory = try temporaryDirectory()
        let invalid = directory.appending(path: "invalid")
        try Data("invalid".utf8).write(to: invalid)
        let cache = StudioCache(directory: directory) { _ in
            try StudioCacheInstaller.verify(invalid, digest: String(repeating: "a", count: 64))
            return invalid
        }
        defer { _ = try? cache.perform("cache.stop", [:]) }
        try cache.perform("cache.start", [:])
        try await wait(cache, for: "downloadFailed")
        XCTAssertTrue((try status(cache)["error"] as? String)?.contains("checksum") == true)
        try cache.perform("cache.start", [:])
        try await wait(cache, for: "downloadFailed")
        try cache.perform("cache.choose", ["path": "/usr/bin/false"])
        try await wait(cache, for: "startFailed")
        XCTAssertThrowsError(try cache.perform("cache.reset", [:]))

        let slow = StudioCache(directory: try temporaryDirectory()) { _ in
            try await Task.sleep(for: .seconds(20))
            return invalid
        }
        try slow.perform("cache.start", [:])
        try slow.perform("cache.cancel", [:])
        try slow.perform("cache.start", ["automatic": true])
        XCTAssertEqual(try status(slow)["phase"] as? String, "downloadFailed")
        XCTAssertEqual(try status(slow)["error"] as? String, "Download cancelled.")
    }

    func testStartupCrashLogRedactionAndFailedResetRollback() async throws {
        let directory = try temporaryDirectory()
        let binary = directory.appending(path: "valkey-server")
        try """
            #!/bin/sh
            if [ "$1" = "--version" ]; then echo 'Valkey server v=9.2.2'; exit 0; fi
            cat >&2
            echo "password SECRET-VALUE" >&2
            echo 'Bad file format reading append only file' >&2
            exit 1
            """.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let folder = directory.appending(path: "Cache")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "damaged")
        try Data("data".utf8).write(to: file)
        let cache = StudioCache(directory: directory)
        defer { _ = try? cache.perform("cache.stop", [:]) }
        try cache.perform("cache.choose", ["path": binary.path])
        try await wait(cache, for: "startFailed")
        let state = try status(cache)
        XCTAssertEqual(state["damaged"] as? Bool, true)
        let logs = try XCTUnwrap(state["logs"] as? String)
        XCTAssertTrue(logs.contains("append only"))
        XCTAssertFalse(logs.contains("SECRET-VALUE"))
        XCTAssertFalse(logs.contains("requirepass"))
        try cache.perform("cache.start", [:])
        try await wait(cache, for: "startFailed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertThrowsError(try cache.perform("cache.reset", [:]))
        XCTAssertEqual(try Data(contentsOf: file), Data("data".utf8))
    }

    func testRedisTypesPersistenceIsolationExpiryAndClear() async throws {
        let candidates = ["/opt/homebrew/bin", "/usr/local/bin"].flatMap { directory in
            ["redis-server", "valkey-server"].map { "\(directory)/\($0)" }
        }
        guard let binary = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw XCTSkip("Install a local Redis or Valkey server to run the loopback integration test.")
        }
        let directory = try temporaryDirectory()
        let first = StudioCache(directory: directory)
        let other = StudioCache(directory: try temporaryDirectory())
        defer {
            _ = try? first.perform("cache.stop", [:])
            _ = try? other.perform("cache.stop", [:])
        }
        for cache in [first, other] {
            try cache.perform("cache.choose", ["path": binary])
            try await wait(cache, for: "ready")
        }
        let pairs: [(String, Any)] = [
            ("string", "Hello\n世界"), ("hash", ["name": "Alex"]), ("list", ["first", "last"]),
            ("set", ["unique"]), ("zset", ["a": 1.25, "b": 0.25])
        ]
        for (type, value) in pairs {
            let args: [String: Any] = ["key": type, "type": type, "value": value, "condition": "missing"]
            try first.perform("cache.set", args)
            XCTAssertThrowsError(try first.perform("cache.set", args))
            XCTAssertTrue(try other.perform("cache.get", ["key": type]) is NSNull)
        }
        try first.perform("cache.stop", [:])
        try first.perform("cache.start", [:])
        try await wait(first, for: "ready")
        for (type, value) in pairs {
            let entry = try XCTUnwrap(first.perform("cache.get", ["key": type]) as? [String: Any])
            XCTAssertEqual(entry["type"] as? String, type)
            XCTAssertEqual(entry["value"] as? NSObject, value as? NSObject)
        }
        let page = try XCTUnwrap(first.perform("cache.scan", ["search": "SET"]) as? [String: Any])
        XCTAssertEqual((page["entries"] as? [[String: Any]])?.count, 2)
        let edit: [String: Any] = ["key": "string", "type": "string", "condition": "exists", "value": "edited", "ttl": 80]
        try first.perform("cache.set", edit)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(try first.perform("cache.get", ["key": "string"]) is NSNull)
        XCTAssertThrowsError(try first.perform("cache.set", edit))
        try other.perform("cache.set", ["key": "list", "type": "string", "value": "other plan"])
        try first.perform("cache.clear", [:])
        XCTAssertTrue(try first.perform("cache.get", ["key": "list"]) is NSNull)
        XCTAssertEqual((try other.perform("cache.get", ["key": "list"]) as? [String: Any])?["value"] as? String, "other plan")
        XCTAssertEqual(try other.perform("cache.delete", ["key": "list"]) as? Bool, true)

        try first.perform("cache.stop", [:])
        let aof = directory.appending(path: "Cache/appendonlydir/appendonly.aof.manifest")
        try Data("invalid manifest".utf8).write(to: aof)
        try first.perform("cache.start", [:])
        try await wait(first, for: "startFailed")
        XCTAssertTrue(try status(first)["damaged"] as? Bool == true)
        try first.perform("cache.reset", [:])
        XCTAssertEqual(try status(first)["phase"] as? String, "ready")
        XCTAssertTrue(try first.perform("cache.get", ["key": "list"]) is NSNull)
    }
}
