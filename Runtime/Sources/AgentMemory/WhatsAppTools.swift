import Foundation

/// Shared IDE tool descriptions. Hosts supply the authenticated agent ID.
public enum WhatsAppTools {
    public static let definitions: [AgentToolDefinition] = {
        let string: JSONValue = ["type":"string"]
        let array: JSONValue = ["type":"array", "items":string]
        func operation(_ name: String, _ description: String, _ fields: [String:JSONValue] = [:], _ required: [String] = []) -> AgentToolDefinition {
            var fields = fields
            var required = required
            var description = description
            if !fields.isEmpty {
                fields["to"] = string
                fields["requestId"] = string
                required += ["to","requestId"]
                description += " Requires owner authorization. Reuse the same requestId on retry. Never retry uncertain delivery or exhausted allowance."
            }
            return AgentToolDefinition(name: "ide__whatsapp_" + name, description: description, inputSchema: [
                "type":"object", "properties":.object(fields), "required":.array(required.map(JSONValue.string)), "additionalProperties":false
            ])
        }
        return [
            operation("get_status","Check WhatsApp connection, supported formats and allowance."),
            operation("list_chats","List WhatsApp destinations without private messages."),
            operation("list_groups","List WhatsApp group destinations without private messages."),
            operation("send_message","Send text. replyTo requires a numeric provider ID.", ["text":string,"mentions":array,"replyTo":string],["text"]),
            operation("react","React to a message. Empty emoji withdraws it.", ["target":["type":"object","properties":["id":string,"remoteJid":string,"fromMe":["type":"boolean"],"participant":string],"required":["id","remoteJid","fromMe"]],"emoji":string],["target","emoji"]),
            operation("create_poll","Send a poll.",["question":string,"options":array,"multiSelect":["type":"boolean"]],["question","options"])
        ] + ["audio","image","file","video","sticker"].map {
            operation("send_" + $0,"Send a WhatsApp " + $0 + " using a Flowcy upload token.",["mediaId":string,"caption":string,"replyTo":string],["mediaId"])
        }
    }()
    public static let names = Set(definitions.map(\.name))
}
