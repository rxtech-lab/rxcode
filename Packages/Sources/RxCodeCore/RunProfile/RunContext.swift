import CryptoKit
import Foundation

/// A branch may change in place. Only the checkout directory identifies a linked tree.
public struct RunInstanceKey: Hashable, Codable, Sendable {
    public let projectID: UUID
    public let profileID: UUID
    public let linkedRoot: String?

    public var checkoutLabel: String {
        linkedRoot.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "main"
    }

    public static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path
    }

    public init(project: Project, profileID: UUID, checkout: String? = nil) {
        projectID = project.id
        self.profileID = profileID
        let path = checkout.map(Self.canonical)
        linkedRoot = path == nil || path == Self.canonical(project.path) ? nil : path
    }
}

public struct RunContext: Sendable {
    public let key: RunInstanceKey
    public let checkoutRoot: String
    public let executionID: UUID

    public init(project: Project, profileID: UUID, checkout: String? = nil) {
        key = RunInstanceKey(project: project, profileID: profileID, checkout: checkout)
        checkoutRoot = key.linkedRoot ?? RunInstanceKey.canonical(project.path)
        executionID = UUID()
    }

    private init(previous: Self) {
        key = previous.key
        checkoutRoot = previous.checkoutRoot
        executionID = UUID()
    }

    public func relaunched() -> Self { Self(previous: self) }
}

public struct RunRouteKey: Codable, Sendable, Hashable {
    public let instance: RunInstanceKey
    public let checkoutGeneration: UInt64
    public let serviceID: String

    public init(instance: RunInstanceKey, checkoutGeneration: UInt64 = 0, serviceID: String = "primary") {
        self.instance = instance
        self.checkoutGeneration = checkoutGeneration
        self.serviceID = serviceID
    }

    /// Field lengths are in UTF-8 bytes, so delimiters in paths or service names are unambiguous.
    private func digest(attempt: Int) -> String {
        let fields = ["rxcode-route-v1", instance.projectID.uuidString, instance.linkedRoot ?? "main",
                      String(checkoutGeneration), instance.profileID.uuidString, serviceID, String(attempt)]
        let encoded = fields.map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(encoded.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func slug(_ value: String) -> String {
        let ascii = value.lowercased().utf8.map { byte -> UInt8 in
            (97...122).contains(byte) || (48...57).contains(byte) ? byte : 45
        }
        let result = String(decoding: ascii, as: UTF8.self).split(separator: "-").joined(separator: "-")
        return result.isEmpty ? "run" : result
    }

    public func hostname(project: String, profile: String, excluding used: Set<String>) -> String {
        var components = [project, instance.checkoutLabel, profile]
        if serviceID != "primary" { components.append(serviceID) }
        let prefix = components.map(Self.slug).joined(separator: "-")
        var attempt = 0
        while true {
            let hash = digest(attempt: attempt)
            for length in 8...61 {
                var readable = prefix.prefix(62 - length)
                while readable.last == "-" { readable.removeLast() }
                let candidate = "\(readable)-\(hash.prefix(length)).localhost"
                if !used.contains(candidate) { return candidate }
            }
            attempt += 1
        }
    }
}
