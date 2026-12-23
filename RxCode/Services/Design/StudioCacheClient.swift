import Darwin
import Foundation
import RxCodeCore

/// A short-lived RESP2 connection. The preview can only invoke the operations below.
nonisolated final class StudioCacheClient {
    static let types = ["string", "hash", "list", "set", "zset"]
    private let fd: Int32
    private var data = Data()
    private var position = 0

    init(port: UInt16, password: String) throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EMFILE) }
        fd = descriptor
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
            setsockopt(fd, SOL_SOCKET, option, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        address.sin_port = port.bigEndian
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else { throw DesignFormatError("Could not connect to the plan’s cache.") }
        guard try command(["AUTH", password]) as? String == "OK" else {
            throw DesignFormatError("Cache authentication failed.")
        }
    }

    deinit { close(fd) }

    @discardableResult
    func command(_ parts: [String]) throws -> Any {
        var payload = Data("*\(parts.count)\r\n".utf8)
        for part in parts {
            payload.append(contentsOf: "$\(part.utf8.count)\r\n".utf8)
            payload.append(contentsOf: part.utf8)
            payload.append(contentsOf: [13, 10])
        }
        try payload.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = send(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset, 0)
                guard count > 0 else { throw DesignFormatError("Cache connection interrupted.") }
                offset += count
            }
        }
        data.removeAll(keepingCapacity: true)
        position = 0
        return try reply(depth: 0)
    }

    private func receive() throws {
        guard data.count <= 8_388_608 else { throw DesignFormatError("Cache reply exceeds 8 MB.") }
        var buffer = [UInt8](repeating: 0, count: 8192)
        let count = recv(fd, &buffer, buffer.count, 0)
        guard count > 0 else { throw DesignFormatError("Cache stopped responding.") }
        data.append(contentsOf: buffer.prefix(count))
    }

    private func reply(depth: Int) throws -> Any {
        let invalid = DesignFormatError("Invalid cache server response.")
        guard depth < 6 else { throw invalid }
        while data[position...].firstIndex(of: 10) == nil { try receive() }
        guard let end = data[position...].firstIndex(of: 10), end >= position + 2 else { throw invalid }
        let prefix = data[position]
        let text = String(decoding: data[(position + 1)..<(end - 1)], as: UTF8.self)
        position = end + 1
        switch prefix {
        case 43: return text
        case 45: throw DesignFormatError("The cache server rejected this operation.")
        case 58:
            guard let number = Int(text) else { throw invalid }
            return number
        case 36, 42:
            guard let length = Int(text), length >= -1, length <= 8_388_608 else { throw invalid }
            if length == -1 { return NSNull() }
            if prefix == 42 { return try (0..<length).map { _ in try reply(depth: depth + 1) } }
            while position + length + 2 > data.count { try receive() }
            defer { position += length + 2 }
            guard let value = String(data: data[position..<(position + length)], encoding: .utf8) else {
                throw DesignFormatError("This cache value contains unsupported binary data.")
            }
            return value
        default: throw invalid
        }
    }

    func perform(_ op: String, _ args: [String: Any]) throws -> Any {
        switch op {
        case "cache.clear":
            try command(["FLUSHDB", "SYNC"])
            return true
        case "cache.scan":
            let cursor = args["cursor"] as? String ?? "0"
            guard UInt64(cursor) != nil,
                  let result = try command(["SCAN", cursor, "COUNT", "50"]) as? [Any],
                  result.count == 2, let next = result.first as? String,
                  let keys = result.last as? [String] else { throw DesignFormatError("Invalid scan cursor.") }
            let search = args["search"] as? String ?? ""
            var entries = [[String: Any]]()
            for key in keys where search.isEmpty || key.localizedCaseInsensitiveContains(search) {
                if let entry = try read(key, withValue: false) { entries.append(entry) }
            }
            return ["entries": entries, "cursor": next] as [String: Any]
        default: break
        }
        guard let key = args["key"] as? String, !key.isEmpty, key.utf8.count <= 4096 else {
            throw DesignFormatError("Enter a key between 1 and 4096 bytes.")
        }
        if op == "cache.get" {
            if let result = try read(key, withValue: true) { return result }
            return NSNull()
        }
        guard op == "cache.delete" || op == "cache.set" else {
            throw DesignFormatError("Unknown cache operation.")
        }
        // WATCH also invalidates the transaction when Redis expires the key.
        try command(["WATCH", key])
        let existing = try read(key, withValue: false)
        if let type = existing?["type"] as? String, !Self.types.contains(type) {
            throw DesignFormatError("This type is read-only.")
        }
        let missing = StudioServiceError("This key expired or was removed. Reload the cache and create a new key.", code: "missing")
        if existing == nil, args["condition"] as? String == "exists" { throw missing }
        if existing != nil, args["condition"] as? String == "missing" {
            throw DesignFormatError("This key already exists.")
        }
        if op == "cache.delete" {
            try command(["MULTI"])
            try command(["DEL", key])
            guard let results = try command(["EXEC"]) as? [Int] else { throw missing }
            return results.first == 1
        }
        let set = try writeCommand(key, args)
        guard let ttl = (args["ttl"] ?? -1) as? Int,
              (args["ttl"] as? NSNumber).map({ CFGetTypeID($0) != CFBooleanGetTypeID() }) ?? true,
              ttl == -1 || (1...Int(Int64.max / 2)).contains(ttl) else {
            throw DesignFormatError("Expiration must be positive milliseconds or -1 for no expiry.")
        }
        try command(["MULTI"])
        try command(["DEL", key])
        try command(set)
        if ttl > 0 { try command(["PEXPIRE", key, String(ttl)]) }
        guard try command(["EXEC"]) is [Any] else { throw missing }
        return true
    }

    private func read(_ key: String, withValue: Bool) throws -> [String: Any]? {
        guard let type = try command(["TYPE", key]) as? String, type != "none",
              let ttl = try command(["PTTL", key]) as? Int, ttl >= 0 || ttl == -1 else { return nil }
        var result: [String: Any] = ["key": key, "type": type, "ttl": ttl]
        guard withValue, Self.types.contains(type) else { return result }
        switch type {
        case "string": result["value"] = try command(["GET", key])
        case "list": result["value"] = try command(["LRANGE", key, "0", "-1"])
        case "set": result["value"] = try command(["SMEMBERS", key])
        default:
            let parts = try command(type == "hash" ? ["HGETALL", key] : ["ZRANGE", key, "0", "-1", "WITHSCORES"])
            guard let items = parts as? [String], items.count.isMultiple(of: 2) else {
                throw DesignFormatError("Invalid cache dictionary.")
            }
            var values = [String: Any]()
            for index in stride(from: 0, to: items.count, by: 2) {
                if type == "hash" { values[items[index]] = items[index + 1] }
                else { values[items[index]] = Double(items[index + 1]) }
            }
            result["value"] = values
        }
        if try command(["EXISTS", key]) as? Int == 0 { return nil }
        return result
    }

    private func writeCommand(_ key: String, _ args: [String: Any]) throws -> [String] {
        switch args["type"] as? String {
        case "string":
            if let value = args["value"] as? String { return ["SET", key, value] }
        case "list", "set":
            if let items = args["value"] as? [String], !items.isEmpty {
                return [(args["type"] as? String == "list") ? "RPUSH" : "SADD", key] + items
            }
        case "hash":
            if let pairs = args["value"] as? [String: String], !pairs.isEmpty {
                return ["HSET", key] + pairs.flatMap { [$0.key, $0.value] }
            }
        case "zset":
            if let scores = args["value"] as? [String: NSNumber], !scores.isEmpty,
               scores.values.allSatisfy({ $0.doubleValue.isFinite && CFGetTypeID($0) != CFBooleanGetTypeID() }) {
                return ["ZADD", key] + scores.flatMap { [$0.value.stringValue, $0.key] }
            }
        default: break
        }
        throw DesignFormatError("Use a valid value for the selected type. Collections need at least one entry.")
    }
}
