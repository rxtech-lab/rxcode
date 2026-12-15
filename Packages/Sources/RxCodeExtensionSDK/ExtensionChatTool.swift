import Foundation

/// The first supported tool schema is a closed object of required string arguments.
/// Service handlers run over XPC. Native render handlers are reserved for verified packages.
public struct ExtensionChatTool: Codable, Hashable, Sendable {
    public struct Schema: Codable, Hashable, Sendable {
        public struct Property: Codable, Hashable, Sendable {
            public let type: String
            public let description: String
        }
        public let type: String
        public let properties: [String: Property]
        public let required: [String]
        public let additionalProperties: Bool
    }

    public let name: String
    public let description: String
    public let inputSchema: Schema
    public let requiredPermissions: [String]
    public let handler: String

    public func qualifiedName(extensionID: String) -> String {
        "ide__x_" + extensionID.replacingOccurrences(of: ".", with: "_") + "__" + name
    }

    public func isValid(extensionID: String) -> Bool {
        let keys = Set(inputSchema.properties.keys)
        guard name.range(of: #"\A[a-z][a-z0-9_]*\z"#, options: .regularExpression) != nil,
              "mcp__rxcode_ide__".utf8.count + qualifiedName(extensionID: extensionID).utf8.count <= 64,
              inputSchema.properties.count <= 32, !description.isEmpty, description.utf8.count <= 2048,
              inputSchema.type == "object", !inputSchema.additionalProperties,
              keys == Set(inputSchema.required), keys.count == inputSchema.required.count,
              inputSchema.properties.values.allSatisfy({ $0.type == "string" }) else { return false }
        switch handler {
        case "service":
            return !requiredPermissions.contains("project.export")
                && Set(requiredPermissions).count == requiredPermissions.count
        case "motionSwiftRender":
            return extensionID == "app.rxlab.extensions.motionswift" && name == "render"
                && keys == ["entry", "composition", "output"]
                && Set(requiredPermissions) == ["project.read", "project.export"]
        default: return false
        }
    }

    public func accepts(_ values: [String: String]) -> Bool {
        Set(values.keys) == Set(inputSchema.required) && values.values.allSatisfy {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= 1024
                && $0.rangeOfCharacter(from: .controlCharacters) == nil
        }
    }
}
