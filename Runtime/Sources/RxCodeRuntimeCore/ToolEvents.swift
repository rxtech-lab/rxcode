import Foundation
import RuntimeProtocol

/// Join SDK tool events by ID within one turn. Keep provider frames and
/// credentials out of the journal and bound the size sent over the relay.
public struct ToolEvents: Sendable {
    private var names = [String: String]()

    public init() {}

    public mutating func start(id: String, name: String) -> RuntimeToolEvent? {
        guard !id.isEmpty, id.utf8.count <= 512, !name.isEmpty else { return nil }
        let label = String(name.prefix(256))
        names[id] = label
        return .init(id: id, name: label)
    }

    public func input(id: String, json: Data) -> RuntimeToolEvent? {
        guard let name = names[id], json.count <= 32_000 else { return nil }
        return .init(id: id, name: name, inputJSON: String(decoding: json, as: UTF8.self))
    }

    public mutating func result(id: String, output: String, failed: Bool) -> RuntimeToolEvent? {
        guard let name = names.removeValue(forKey: id) else { return nil }
        return .init(id: id, name: name, output: String(output.prefix(32_000)), failed: failed)
    }
}
