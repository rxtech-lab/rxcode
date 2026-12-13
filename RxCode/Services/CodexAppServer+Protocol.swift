import Foundation
import RxCodeCore
import os

extension CodexAppServer {
    nonisolated func initializeParams() -> [String: JSONValue] {
        [
            "clientInfo": .object([
                "name": .string("RxCode"),
                "title": .string("RxCode"),
                "version": .string(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0")
            ]),
            "capabilities": .object([:])
        ]
    }

    /// Main agents coordinate work, with native Computer Use available by opt-in.
    static func toolRoleOverrides(_ role: AgentToolRole, allowsComputerUse: Bool = false) -> [String] {
        guard role == .mainAgent else { return [] }
        var features = ["shell_tool", "unified_exec", "multi_agent", "multi_agent_v2", "apps", "remote_plugin",
                        "browser_use", "browser_use_external", "in_app_browser", "image_generation", "code_mode", "hooks"]
        if !allowsComputerUse { features += ["plugins", "computer_use"] }
        return features.flatMap { ["-c", "features.\($0)=false"] }
    }

    static func request(id: Int, method: String, params: [String: JSONValue]) -> JSONValue {
        request(id: id, method: method, params: .object(params))
    }

    static func request(id: Int, method: String, params: JSONValue) -> JSONValue {
        .object(["jsonrpc": .string("2.0"), "id": .number(Double(id)), "method": .string(method), "params": params])
    }

    static func response(id: String, result: [String: JSONValue]) -> JSONValue {
        let idValue = Double(id).map(JSONValue.number) ?? .string(id)
        return .object(["jsonrpc": .string("2.0"), "id": idValue, "result": .object(result)])
    }

    static func notification(method: String, params: [String: JSONValue]) -> JSONValue {
        .object(["jsonrpc": .string("2.0"), "method": .string(method), "params": .object(params)])
    }

    static func writeJSONLine(_ value: JSONValue, to handle: FileHandle) throws {
        let data = try JSONEncoder().encode(value)
        try handle.write(contentsOf: data)
        try handle.write(contentsOf: Data([0x0A]))
    }

    static func decodeObject(_ line: String) -> [String: JSONValue]? {
        guard let data = line.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
        return value.objectValue
    }

    static func decodeJSONValue(_ text: String) -> JSONValue? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }
}
