import Foundation

public struct AgentAppCode: Codable, Sendable, Hashable {
    public enum Language: String, Codable, Sendable { case javascript, swift }
    public let id: UUID
    public let language: Language
    public let source: String
    public let power: Bool?
    public let interval: Int?
    public let state: [String: JSONValue]?

    public init(json: JSONValue) throws {
        self = try JSONDecoder().decode(Self.self, from: JSONEncoder().encode(json))
        guard !source.isEmpty, source.utf8.count <= 32768,
              interval.map({ (15...86400).contains($0) }) ?? true else { throw AgentAppError.invalid }
    }
}

public enum AgentAppError: LocalizedError {
    case invalid, stale, unavailable
    public var errorDescription: String? {
        switch self {
        case .invalid: "Invalid app definition, interval or handler output."
        case .stale: "This app has changed. Reopen it and try again."
        case .unavailable: "Reconnect to the Mac running this app."
        }
    }
}

public struct AgentApp: Codable, Sendable, Identifiable, Hashable {
    public enum Status: String, Codable, Sendable { case pending, running, stopped }
    public let id: UUID
    public let owner: String
    public let title: String
    public let host: String
    public let spec: JSONUISpec
    public var revision = UUID()
    public var status = Status.pending
    public var interval: Int?
    public var state: [String: JSONValue]
    public var inputs: [String: JSONValue]
    public var updated: Date?
    public var failure: String?

    public init(owner: String, title: String, host: String, spec: JSONUISpec, code: AgentAppCode) throws {
        guard spec.issues.isEmpty, !title.isEmpty, title.count <= 120 else { throw AgentAppError.invalid }
        self.id = code.id
        self.owner = owner
        self.title = title
        self.host = host
        self.spec = spec
        self.interval = code.interval
        self.state = code.state ?? [:]
        self.inputs = spec.initialValues
        try validate()
    }

    public func validate() throws {
        guard try JSONEncoder().encode(self).count <= 65536 else { throw AgentAppError.invalid }
    }

    public var rendered: JSONUISpec {
        var result = spec
        // Older power cards used telemetryAt for the battery record and described it as a sample.
        let bindings = Set(spec.elements.values.compactMap { $0.props["value"]?["bind"]?.stringValue })
        let powerCard = bindings.contains("inputWatts") && bindings.contains("loadWatts")
        let legacyPower = powerCard && bindings.contains("telemetryAt")
        // The host supplies refresh on each platform, including for saved cards.
        let removed = Set(spec.elements.compactMap { id, element -> String? in
            guard element.type == "Button", element.props["action"]?["type"]?.stringValue == "invoke",
                  element.props["action"]?["name"]?.stringValue == "refresh" else { return nil }
            return id
        })
        for (id, element) in spec.elements {
            if removed.contains(id) {
                result.elements[id] = id == spec.root ? JSONUIElement(type: "Stack") : nil
                continue
            }
            result.elements[id]?.children.removeAll { removed.contains($0) }
            if legacyPower, id == "message", element.type == "Text",
               spec.elements[spec.root]?.children.first == id {
                result.elements[id]?.props["text"] = .string("Mac power readings are estimates. Individual power field times are unknown.")
            }
            for (key, value) in element.props where key != "action" {
                if let field = value["bind"]?.stringValue {
                    if powerCard, key == "value", field == "telemetryAt" || field == "batteryRecordAt" {
                        result.elements[id]?.props["label"] = .string("Battery record time")
                    }
                    let stalePower = powerCard && state["stale"] == .bool(true)
                        && ["inputWatts", "loadWatts", "batteryWatts", "adapterRatedWatts"].contains(field)
                    if let bound = state[field], bound != .null, !stalePower {
                        result.elements[id]?.props[key] = bound
                    } else {
                        result.elements[id]?.props[key] = value["fallback"] ?? .string("Unavailable")
                    }
                }
            }
        }
        return result
    }

    public func accepts(_ name: String) -> Bool {
        name == "refresh" || hasButton(name)
    }

    public func hasButton(_ name: String) -> Bool {
        spec.elements.values.contains {
            $0.type == "Button" && $0.props["action"]?["type"]?.stringValue == "invoke"
                && $0.props["action"]?["name"]?.stringValue == name && !name.isEmpty
        }
    }
}

public enum AgentAppAction: Codable, Sendable {
    case review, approve, stop, resume, delete, interval(Int?), invoke(String, [String: JSONValue])
}

public struct AgentAppCommand: Codable, Sendable {
    public let id: UUID
    public let owner: String
    public let revision: UUID
    public let action: AgentAppAction
    public var reviewedCode: AgentAppCode?
    public var frozenInputs: [String: JSONValue]?

    public init(_ app: AgentApp, _ action: AgentAppAction) {
        id = app.id
        owner = app.owner
        revision = app.revision
        self.action = action
    }
}
