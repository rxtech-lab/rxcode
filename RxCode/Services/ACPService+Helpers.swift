import Foundation
import RxCodeCore
import os

// MARK: - File / Capability / Tool-Call Helpers

extension ACPService {

    func generatePlainResponse(
        prompt: String,
        model: String?,
        spec: ACPClientSpec,
        cwd: String,
        textOnly: Bool = false
    ) async -> String? {
        guard let client = SDKBackendFactory.makeACPClient(spec) else { return nil }
        return await SDKTextResponse.run(client, prompt: prompt, model: model, cwd: cwd, timeout: textOnly ? 30 : 90)
    }

    static func parseModelConfig(from result: JSONValue) -> ACPModelConfig? {
        guard let configOptions = result.objectValue?["configOptions"]?.arrayValue else { return nil }
        for option in configOptions {
            guard let obj = option.objectValue,
                  obj["category"]?.stringValue == "model",
                  obj["type"]?.stringValue == "select",
                  let configId = obj["id"]?.stringValue,
                  let opts = obj["options"]?.arrayValue
            else { continue }

            var flattened: [ACPModelOption] = []
            for entry in opts {
                guard let entryObj = entry.objectValue else { continue }
                if let groupOpts = entryObj["options"]?.arrayValue {
                    for groupEntry in groupOpts {
                        if var parsed = parseSelectOption(groupEntry) {
                            parsed.groupId = entryObj["group"]?.stringValue
                            parsed.groupName = entryObj["name"]?.stringValue
                            flattened.append(parsed)
                        }
                    }
                } else if let parsed = parseSelectOption(entry) {
                    flattened.append(parsed)
                }
            }
            guard !flattened.isEmpty else { continue }
            return ACPModelConfig(
                configId: configId,
                currentValue: obj["currentValue"]?.stringValue,
                options: flattened
            )
        }
        return nil
    }

    struct ThinkingSelector: Sendable {
        let id: String
        var currentValue: String?
        let levels: [ReasoningLevel]
    }

    static func parseThinkingSelector(from result: JSONValue) -> ThinkingSelector? {
        for config in result["configOptions"]?.arrayValue ?? [] {
            guard config["category"]?.stringValue == "thought_level",
                  config["type"]?.stringValue == "select",
                  let id = config["id"]?.stringValue, !id.isEmpty else { continue }
            var seen = Set<String>()
            let levels = (config["options"]?.arrayValue ?? []).flatMap { entry in
                (entry["options"]?.arrayValue ?? [entry]).compactMap { option -> ReasoningLevel? in
                    guard let value = option["value"]?.stringValue, !value.isEmpty,
                          seen.insert(value).inserted else { return nil }
                    return ReasoningLevel(
                        id: value, displayName: option["name"]?.stringValue ?? value,
                        levelDescription: option["description"]?.stringValue
                    )
                }
            }
            if !levels.isEmpty {
                return ThinkingSelector(id: id, currentValue: config["currentValue"]?.stringValue, levels: levels)
            }
        }
        return nil
    }

    // MARK: - Tool Call Normalization
    static func parseSelectOption(_ value: JSONValue) -> ACPModelOption? {
        guard let obj = value.objectValue,
              let val = obj["value"]?.stringValue,
              let name = obj["name"]?.stringValue
        else { return nil }
        return ACPModelOption(
            value: val,
            name: name,
            description: obj["description"]?.stringValue
        )
    }

    static func modelListDescription(_ options: [ACPModelOption]) -> String {
        options.map { option in
            option.name == option.value ? option.value : "\(option.value) (\(option.name))"
        }.joined(separator: ", ")
    }
}

// MARK: - JSONValue Conveniences

extension JSONValue {
    nonisolated var intValue: Int? {
        if case .number(let n) = self { return Int(n) }
        return nil
    }
    nonisolated var shortDescription: String {
        switch self {
        case .object(let o): return "object(\(o.count) keys)"
        case .array(let a): return "array(\(a.count))"
        case .string(let s): return s.prefix(80).description
        case .number(let n): return "\(n)"
        case .bool(let b): return "\(b)"
        case .null: return "null"
        }
    }
}
