import Foundation

public struct WhatsAppState: Decodable, Sendable {
    public struct Agent: Decodable, Identifiable, Sendable {
        public let id: String
        public let name: String
        public let localId: String?
        public let online: Bool
        public let kind: String
        public let canSend: Bool
        /// False until the app on that computer picked up the job. Missing from older servers.
        public let registered: Bool?
    }

    /// The person who signed in from WhatsApp.
    public struct Person: Decodable, Sendable {
        public let name: String?
        public let masked: String
    }

    public struct Counts: Decodable, Sendable {
        public let pending, processing: Int
    }

    public let state: String
    public let receiver, chatUrl: String?
    public let version: Int
    public let configured: Bool
    public let person: Person?
    public let agents: [Agent]
    public let counts: Counts

    /// The chosen agent, by either of its ids.
    public func answers(_ agentID: String) -> Bool {
        agents.contains { $0.id == receiver && ($0.id == agentID || $0.localId == agentID) }
    }
}

public extension CloudAgentClient {
    static var whatsAppOrigin: URL {
        #if DEBUG
        URL(string: "http://localhost:3000")!
        #else
        defaultBaseURL
        #endif
    }

    func whatsApp(_ path: String = "connection", method: String = "GET", body: [String: JSONValue]? = nil) async throws -> Data {
        var request = URLRequest(url: Self.whatsAppOrigin.appending(path: "api/v1/whatsapp/" + path),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
        request.httpMethod = method
        if method != "GET" {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body ?? [:])
        }
        for refresh in [false, true] {
            let signed = try await authorizedRequest(request, refresh: refresh)
            let (data, response) = try await session.data(for: signed)
            if (response as? HTTPURLResponse)?.statusCode == 401 && !refresh { continue }
            try Self.validate(response, data: data)
            return data
        }
        throw CloudAgentClientError.signInRequired
    }

    func whatsAppState() async throws -> WhatsAppState {
        try await JSONDecoder().decode(WhatsAppState.self, from: whatsApp())
    }

    func registerWhatsAppHost(id: UUID, name: String, key: String, linux: Bool = false) async throws {
        _ = try await whatsApp("hosts", method: "POST", body: [
            "localId": .string(id.uuidString.lowercased()), "name": .string(name),
            "kind": .string(linux ? "linux" : "mac"), "hostKey": .string(key)
        ])
    }
}
