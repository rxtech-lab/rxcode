import CryptoKit
import Foundation
import RxCodeCore

/// An agent-built values form for one chart: a JSON Schema whose nesting
/// mirrors the chart's values.yaml.
nonisolated struct HelmValuesForm: Codable, Sendable, Equatable {
    var summary: String?
    /// The JSON Schema as a JSON string, as JSONSchemaForm consumes it.
    var schema: String
    var generatedBy: String
    var chartVersion: String

    struct Field: Sendable, Equatable {
        let path: [String]
        let type: String
        let title: String?
        let description: String?
        let format: String?
        let options: [JSONValue]?
        let defaultValue: JSONValue?

        var dottedPath: String { path.joined(separator: ".") }
        var isSecret: Bool { format == "password" }
    }

    /// The schema's leaf fields in a stable order.
    var fields: [Field] {
        guard let data = schema.data(using: .utf8),
              let root = try? JSONDecoder().decode(JSONValue.self, from: data) else { return [] }
        var result: [Field] = []
        Self.collect(root, path: [], into: &result)
        return result
    }

    private static func collect(_ node: JSONValue, path: [String], into result: inout [Field]) {
        let object = node.objectValue ?? [:]
        if let properties = object["properties"]?.objectValue, object["type"]?.stringValue ?? "object" == "object" {
            for key in properties.keys.sorted() {
                if let child = properties[key] { collect(child, path: path + [key], into: &result) }
            }
            return
        }
        guard !path.isEmpty else { return }
        result.append(Field(
            path: path,
            type: object["type"]?.stringValue ?? "string",
            title: object["title"]?.stringValue,
            description: object["description"]?.stringValue,
            format: object["format"]?.stringValue,
            options: object["enum"]?.arrayValue,
            defaultValue: object["default"]
        ))
    }

    /// Converts `value` to the field's JSON type, or nil when it can't be.
    static func coerce(_ value: JSONValue, to type: String) -> JSONValue? {
        switch (type, value) {
        case (_, .null): return nil
        case ("string", .string): return value
        case ("string", .number), ("string", .bool): return .string(HelmValuesYAML.plainText(HelmValuesYAML.format(value)))
        case ("integer", .number(let n)): return .number(n.rounded())
        case ("integer", .string(let s)): return Double(s).map { .number($0.rounded()) }
        case ("number", .number): return value
        case ("number", .string(let s)): return Double(s).map(JSONValue.number)
        case ("boolean", .bool): return value
        case ("boolean", .string(let s)):
            switch s.lowercased() {
            case "true", "yes", "on": return .bool(true)
            case "false", "no", "off": return .bool(false)
            default: return nil
            }
        case ("array", .array), ("object", .object): return value
        default: return nil
        }
    }

    /// Parses an agent reply into a form. Returns nil for unusable replies.
    static func parse(reply: String, chartVersion: String, generatedBy: String) -> HelmValuesForm? {
        guard let object = HelmAgentReply.object(in: reply),
              var schema = object["schema"]?.objectValue,
              let properties = schema["properties"]?.objectValue, !properties.isEmpty else { return nil }
        schema["type"] = "object"
        schema["required"] = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(JSONValue.object(schema)), let text = String(data: data, encoding: .utf8) else { return nil }
        let form = HelmValuesForm(summary: object["summary"]?.stringValue, schema: text,
                                  generatedBy: generatedBy, chartVersion: chartVersion)
        return form.fields.isEmpty ? nil : form
    }
}

/// Finds the JSON object in an agent reply that may wrap it in prose or a code fence.
nonisolated enum HelmAgentReply {
    static func object(in reply: String) -> [String: JSONValue]? {
        guard let start = reply.firstIndex(of: "{"), let end = reply.lastIndex(of: "}"), start < end,
              let data = String(reply[start...end]).data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
        return value.objectValue
    }
}

/// What a user entered in the install sheet for one chart on one cluster,
/// kept until the chart is installed or the draft is discarded.
nonisolated struct HelmInstallDraft: Codable, Sendable, Equatable {
    var chart: String
    var context: String
    var version: String
    var namespace: String
    var release: String
    var createNamespace: Bool
    /// The edited values.yaml, or nil when it matches the chart's defaults.
    var yaml: String?
    var form: HelmValuesForm?
    /// The form's values as JSON.
    var formValues: String?
    var updatedAt = Date()

    static func load(chart: String, context: String) -> HelmInstallDraft? {
        guard let data = try? Data(contentsOf: url(chart: chart, context: context)) else { return nil }
        return try? JSONDecoder().decode(HelmInstallDraft.self, from: data)
    }

    func save() async {
        let url = Self.url(chart: chart, context: context)
        let data = try? JSONEncoder().encode(self)
        await Task.detached(priority: .utility) {
            guard let data else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            // Values can hold credentials, so only the user can read drafts.
            try? data.write(to: url, options: [.atomic, .completeFileProtection])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }.value
    }

    static func delete(chart: String, context: String) {
        try? FileManager.default.removeItem(at: url(chart: chart, context: context))
    }

    private static func url(chart: String, context: String) -> URL {
        let digest = SHA256.hash(data: Data("\(context)\u{0}\(chart)".utf8)).map { String(format: "%02x", $0) }.joined()
        return URL.applicationSupportDirectory.appending(path: "RxCode/Kubernetes/HelmDrafts/\(digest).json")
    }
}

/// Values files written for one `helm install` and removed afterwards.
nonisolated struct HelmValuesFiles {
    let directory: URL
    private(set) var files: [URL] = []

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "rxcode-helm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    mutating func add(_ text: String, name: String) throws {
        let url = directory.appending(path: name)
        try Data(text.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        files.append(url)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}
