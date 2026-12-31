import Foundation

/// The document operations of one memory database. The Mac routes them between
/// its databases, a runtime has a single store.
public protocol AgentMemoryDocuments: Sendable {
    func collections(_ scope: MemoryDatabaseScope) async throws -> [MemoryCollectionSummary]
    func search(_ request: MemorySearch, scope: MemoryDatabaseScope) async throws -> MemoryDatabasePage
    func insert(_ request: MemoryInsert, scope: MemoryDatabaseScope) async throws -> MemoryInsertReceipt
    func update(_ request: MemoryUpdate, scope: MemoryDatabaseScope) async throws -> MemoryDatabaseRecord
    func delete(_ request: MemoryDelete, scope: MemoryDatabaseScope) async throws -> MemoryInsertReceipt
}

public typealias AgentMemoryTool = AgentToolDefinition

public struct AgentToolDefinition: Sendable {
    public let name: String
    public let description: String
    public let inputSchema: JSONValue
}

/// The memory tools that every agent has, on the Mac and on a paired runtime.
public enum AgentMemoryTools {
    public static let readNames: Set<String> = ["ide__memory_list_collections", "ide__memory_find_documents", "ide__memory_graph_find"]
    public static let writeNames: Set<String> = [
        "ide__memory_insert_document", "ide__memory_update_document", "ide__memory_delete_document",
        "ide__memory_graph_save_entity", "ide__memory_graph_save_relationship",
    ]

    public static let notesGuidance = "list, add, update or delete your memory notes. Save durable preferences, facts and decisions the user shares, and keep notes current instead of duplicating them."

    /// For agents whose instructions don't already describe the tools one by one.
    public static let guidance = """
        - \(notes.name): \(notesGuidance)
        - ide__memory_list_collections, ide__memory_find_documents and the other document tools: save and query structured JSON records, for facts with fields.
        - ide__memory_graph_find and the other graph tools: save and look up how people, projects and things relate.
        """

    public static let notes = AgentMemoryTool(
        name: "ide__agent_memory",
        description: "Read and maintain your own durable memory as an RxCode agent. action=list returns every note; add saves a new note; update replaces a note's content; delete removes one. Save preferences, facts and decisions worth keeping across conversations. Keep notes short and current; update instead of duplicating.",
        inputSchema: [
            "type": "object",
            "properties": [
                "action": ["type": "string", "description": "list, add, update or delete.", "enum": ["list", "add", "update", "delete"]],
                "id": ["type": "string", "description": "Note id for update and delete."],
                "content": ["type": "string", "description": "Note text for add and update."],
                "kind": ["type": "string", "description": "preference, fact, decision or note. Defaults to note.",
                         "enum": ["preference", "fact", "decision", "note"]],
            ],
            "required": ["action"],
        ])

    public static let database: [AgentMemoryTool] = [
        tool("graph_find", "Find entities by name and see their incoming and outgoing relationships in the local graph. Omit query to see up to 20 entities. Use graph memory for connections between entities.", ["query": "string"]),
        tool("graph_save_entity", "Save an entity in this agent's local memory graph. Generate a UUID for a new entity or reuse its returned id to rename it.", required: ["id", "name"]),
        tool("graph_save_relationship", "Save a directed relationship between existing graph entity UUIDs. Generate a UUID for a new relationship or reuse its returned id to edit it.", required: ["id", "source", "target", "label"]),
        tool("list_collections", "List collections and record counts in this agent's active memory database. Use structured records for facts with fields you will query or update later. Use the existing memory note tools for prose and preferences."),
        tool("find_documents", "Search the active memory database. To find a record by its returned id, use filter {\"_id\":\"record-id\"}. Example field filter {\"device.os\":\"macOS\",\"status\":\"failing\"}. Conditions are ANDed. Supports $eq, $ne, $in, $exists and numeric $gt, $gte, $lt, $lte. Equality to null includes missing fields. Combine $eq:null with $exists:true for explicit null. Sort by a field with {\"field\":\"device.os\",\"descending\":false}. Missing and null sort together, followed by booleans, numbers and UTF-8 strings. Ties sort by _id. Keep the filter and sort unchanged when continuing with page_token.",
                   ["filter": "object", "sort": "object", "limit": "integer", "page_token": "string"], required: ["collection"]),
        tool("insert_document", "Save a JSON record the user asks to remember. Example collection test_results, document {\"platform\":\"macOS\",\"status\":\"failing\",\"test\":\"export\"}. Generate a unique request_id once and reuse it for any retry of this same insert. Optional id is an immutable record ID.",
                   ["id": "string", "request_id": "string", "document": "object"], required: ["collection", "request_id", "document"]),
        tool("update_document", "Edit a record by ID using its last-read revision. Example set {\"status\":\"fixed\"}, unset [\"device.note\"]. Set to null to keep a field with a null value. On revision conflict, use find_documents with filter {\"_id\":\"record-id\"} to reread the record before retrying.",
                   ["revision": "string", "set": "object", "unset": "array"], required: ["collection", "id", "revision"]),
        tool("delete_document", "Delete a record by ID using its last-read revision. After a conflict or an unknown outcome, use find_documents with filter {\"_id\":\"record-id\"} to reread the record.",
                   ["revision": "string"], required: ["collection", "id", "revision"]),
    ]

    private static func tool(_ name: String, _ description: String, _ optional: [String: String] = [:], required: [String] = []) -> AgentMemoryTool {
        var types = optional
        for name in required where types[name] == nil { types[name] = "string" }
        var properties = types.mapValues { JSONValue.object(["type": .string($0)]) }
        if properties["unset"] != nil { properties["unset"] = ["type": "array", "items": ["type": "string"]] }
        if properties["sort"] != nil {
            properties["sort"] = ["type": "object", "properties": ["field": ["type": "string"], "descending": ["type": "boolean"]],
                                  "required": ["field"], "additionalProperties": false]
        }
        return AgentMemoryTool(name: "ide__memory_" + name, description: description,
                               inputSchema: .object(["type": "object", "properties": .object(properties),
                                                    "required": .array(required.map(JSONValue.string)), "additionalProperties": false]))
    }

    // MARK: - Calls

    /// Runs one database tool and returns its JSON text. Throws `MemoryDatabaseError` for the agent to read.
    public static func call(_ name: String, arguments: JSONValue, scope: MemoryDatabaseScope,
                            documents: some AgentMemoryDocuments, graph store: AgentGraphMemoryStore,
                            directory: URL) async throws -> String {
        switch name {
        case "ide__memory_graph_find":
            try check(arguments, keys: ["query"])
            let query = try string("query", in: arguments) ?? ""
            let graph = try await store.read(scope: scope, in: directory)
            let matches = graph.entities.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
            let entities = Array(matches.prefix(20))
            let ids = Set(entities.map(\.id))
            let links = graph.relationships.filter { ids.contains($0.source) || ids.contains($0.target) }
            let relationships = Array(links.prefix(40))
            let endpoints = Set(relationships.flatMap { [$0.source, $0.target] })
            return try text(GraphSearchResult(entities: entities, relationships: relationships,
                relatedEntities: graph.entities.filter { endpoints.contains($0.id) && !ids.contains($0.id) },
                truncated: matches.count > entities.count || links.count > relationships.count))
        case "ide__memory_graph_save_entity":
            try check(arguments, keys: ["id", "name"])
            let id = try graphID("id", arguments)
            let entity = AgentMemoryGraph.Entity(id: id, name: try required("name", arguments))
            let graph = try await store.apply(.saveEntity(entity), scope: scope, in: directory)
            return try text(graph.entities.first { $0.id == id })
        case "ide__memory_graph_save_relationship":
            try check(arguments, keys: ["id", "source", "target", "label"])
            let id = try graphID("id", arguments)
            let link = AgentMemoryGraph.Relationship(id: id, source: try graphID("source", arguments),
                target: try graphID("target", arguments), label: try required("label", arguments))
            let graph = try await store.apply(.saveRelationship(link), scope: scope, in: directory)
            return try text(graph.relationships.first { $0.id == id })
        case "ide__memory_list_collections":
            try check(arguments, keys: [])
            return try text(await documents.collections(scope))
        case "ide__memory_find_documents":
            try check(arguments, keys: ["collection", "filter", "sort", "limit", "page_token"])
            let sortArgs = arguments["sort"] ?? [:]
            try check(sortArgs, keys: ["field", "descending"])
            let descending = sortArgs["descending"]?.boolValue
            if sortArgs["descending"] != nil && descending == nil { throw MemoryValidation.invalid("sort.descending must be a boolean.") }
            let field = try string("field", in: sortArgs, required: arguments["sort"] != nil) ?? "_id"
            var limit = 20
            if let value = arguments["limit"] {
                guard let integer = value.numberValue.flatMap(Int.init(exactly:)) else { throw MemoryValidation.invalid("limit must be an integer.") }
                limit = integer
            }
            let request = try MemorySearch(collection: required("collection", arguments),
                filter: object("filter", in: arguments), sort: .init(field: field, descending: descending ?? false),
                limit: limit, pageToken: string("page_token", in: arguments))
            return try page(await documents.search(request, scope: scope))
        case "ide__memory_insert_document":
            try check(arguments, keys: ["collection", "id", "request_id", "document"])
            let request = try MemoryInsert(collection: required("collection", arguments),
                requestID: required("request_id", arguments), id: string("id", in: arguments),
                document: object("document", in: arguments, required: true))
            return try text(await documents.insert(request, scope: scope))
        case "ide__memory_update_document":
            try check(arguments, keys: ["collection", "id", "revision", "set", "unset"])
            var unset: [String] = []
            if let value = arguments["unset"] {
                guard let values = value.arrayValue, values.allSatisfy({ $0.stringValue != nil }) else {
                    throw MemoryValidation.invalid("unset must be an array of field paths.")
                }
                unset = values.compactMap(\.stringValue)
            }
            let request = try MemoryUpdate(collection: required("collection", arguments),
                id: required("id", arguments), revision: required("revision", arguments),
                set: object("set", in: arguments), unset: unset)
            return try text(await documents.update(request, scope: scope))
        case "ide__memory_delete_document":
            try check(arguments, keys: ["collection", "id", "revision"])
            let request = try MemoryDelete(collection: required("collection", arguments),
                id: required("id", arguments), revision: required("revision", arguments))
            return try text(await documents.delete(request, scope: scope))
        default: throw MemoryValidation.invalid("Unknown memory database tool.")
        }
    }

    /// Runs the notes tool on one agent's notes. Nil when the notes did not change.
    public static func callNotes(_ arguments: JSONValue, agent: UUID, notes: [AgentMemoryNote]) throws
        -> (result: String, updated: [AgentMemoryNote]?) {
        let kind = arguments["kind"]?.stringValue.flatMap(AgentMemoryNote.Kind.init(rawValue:))
        let content = arguments["content"]?.stringValue ?? ""
        func id() throws -> UUID {
            guard let id = arguments["id"]?.stringValue.flatMap(UUID.init(uuidString:)) else { throw MemoryValidation.invalid("id must be a UUID.") }
            return id
        }
        func json(_ note: AgentMemoryNote) -> JSONValue {
            ["id": .string(note.id.uuidString), "kind": .string(note.kind.rawValue), "content": .string(note.content),
             "source": .string(note.source.rawValue), "updated_at": .string(ISO8601DateFormatter().string(from: note.updatedAt))]
        }
        var notes = notes
        switch arguments["action"]?.stringValue ?? "list" {
        case "list":
            return (try text(JSONValue.array(notes.sorted { $0.updatedAt > $1.updatedAt }.map(json))), nil)
        case "add":
            let note = try notes.add(content, kind: kind ?? .note, source: .agent, agent: agent)
            return (try text(["saved": json(note)] as JSONValue), notes)
        case "update":
            let note = try notes.update(id(), content: content, kind: kind)
            return (try text(["updated": json(note)] as JSONValue), notes)
        case "delete":
            let id = try id()
            try notes.delete(id)
            return ("Deleted memory note \(id.uuidString).", notes)
        default:
            throw MemoryValidation.invalid("action must be list, add, update or delete.")
        }
    }

    /// The text of a failed call, with the revision an agent needs to retry.
    public static func failure(_ error: MemoryDatabaseError) -> String {
        var fields: [String: JSONValue] = ["code": .string(error.code.rawValue), "message": .string(error.message)]
        fields["current_revision"] = error.currentRevision.map(JSONValue.string)
        return (try? text(JSONValue.object(fields))) ?? error.message
    }

    // MARK: - Arguments and results

    private struct GraphSearchResult: Encodable {
        let entities: [AgentMemoryGraph.Entity]
        let relationships: [AgentMemoryGraph.Relationship]
        let relatedEntities: [AgentMemoryGraph.Entity]
        let truncated: Bool
    }

    private static func text(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    /// Rename only the page's own property. Keys inside a document belong to the user.
    private static func page(_ page: MemoryDatabasePage) throws -> String {
        let records = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(page.records))
        let result: JSONValue = ["records": records, "page_token": page.pageToken.map(JSONValue.string) ?? .null]
        return String(decoding: try MemoryValidation.canonical(result), as: UTF8.self)
    }

    private static func graphID(_ key: String, _ arguments: JSONValue) throws -> UUID {
        let value = try required(key, arguments)
        guard let id = UUID(uuidString: value) else { throw MemoryValidation.invalid("\(key) must be a UUID.") }
        return id
    }

    private static func check(_ arguments: JSONValue, keys: Set<String>) throws {
        guard let object = arguments.objectValue, Set(object.keys).isSubset(of: keys) else {
            throw MemoryValidation.invalid("Pass only the stated tool arguments.")
        }
    }

    private static func required(_ name: String, _ arguments: JSONValue) throws -> String {
        guard let value = try string(name, in: arguments, required: true) else { throw MemoryValidation.invalid("\(name) is required.") }
        return value
    }

    private static func string(_ name: String, in arguments: JSONValue, required: Bool = false) throws -> String? {
        if let value = arguments[name]?.stringValue { return value }
        if required || arguments[name] != nil { throw MemoryValidation.invalid("\(name) must be a string.") }
        return nil
    }

    private static func object(_ name: String, in arguments: JSONValue, required: Bool = false) throws -> [String: JSONValue] {
        if let value = arguments[name]?.objectValue { return value }
        if required || arguments[name] != nil { throw MemoryValidation.invalid("\(name) must be a JSON object.") }
        return [:]
    }
}
