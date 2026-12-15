import Foundation
import Observation
import RxCodeCore

nonisolated enum MediaGenerationKind: String, CaseIterable, Codable, Identifiable, Sendable {
    case image, video, music, audio
    var id: String { rawValue }
    var title: String { self == .audio ? "Narration" : rawValue.capitalized }

    static func toolKind(_ value: String) -> Self? {
        ["narration", "narrative", "speech"].contains(value) ? .audio : Self(rawValue: value)
    }

    func supports(_ model: LocalModelInfo) -> Bool {
        model.studioKind == studio && (self != .audio || LocalAudioMode(model: model) == .speech)
    }
    private var studio: LocalStudioKind? {
        switch self { case .image: .image; case .video: .video; case .audio: .audio; case .music: nil }
    }
}

nonisolated struct MediaGenerationSelection: Codable, Hashable, Sendable {
    enum Provider: String, CaseIterable, Codable, Sendable { case codex, local, flowcy }
    var provider: Provider
    var model: String
    static let codex = Self(provider: .codex, model: "")
    var key: String { "\(provider.rawValue):\(model)" }
}

@MainActor @Observable
final class MediaGenerationPreferences {
    static let shared = MediaGenerationPreferences()
    private static let key = "media.generation.selections.v1"
    var selections: [String: MediaGenerationSelection] {
        didSet { if let data = try? JSONEncoder().encode(selections) { defaults.set(data, forKey: Self.key) } }
    }
    private static let optionsKey = "media.generation.flowcyOptions.v1"
    private var options: [String: [String: JSONValue]] {
        didSet {
            if let data = try? JSONEncoder().encode(options) { defaults.set(data, forKey: Self.optionsKey) }
        }
    }

    func options(for kind: MediaGenerationKind, model: String) -> [String: JSONValue] {
        options["\(kind.rawValue):\(model)"] ?? [:]
    }

    func saveOptions(_ values: [String: JSONValue], for kind: MediaGenerationKind, model: String) {
        options["\(kind.rawValue):\(model)"] = values.isEmpty ? nil : values
    }

    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        options = defaults.data(forKey: Self.optionsKey).flatMap {
            try? JSONDecoder().decode([String: [String: JSONValue]].self, from: $0)
        } ?? [:]
        selections = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([String: MediaGenerationSelection].self, from: $0) } ?? ["image": .codex]
    }
    func selection(_ kind: MediaGenerationKind) -> MediaGenerationSelection? {
        selections[kind.rawValue]
    }
}

nonisolated struct FlowcyMediaModel: Codable, Equatable, Identifiable, Sendable {
    let modelId: String
    let alias: String
    let provider: String
    let labels: [String]
    // Optional for older saved pet voice selections.
    var capabilities: [String]? = nil
    var id: String { modelId }

    func supports(_ kind: MediaGenerationKind) -> Bool {
        let values = capabilities ?? labels
        switch kind {
        case .audio: return values.contains("speech") || (values.contains("audio") && !values.contains("music"))
        default: return values.contains(kind.rawValue)
        }
    }

    static func catalog(_ response: JSONValue) throws -> [Self] {
        guard let rows = response["models"]?.arrayValue else {
            throw IDEToolError.handlerFailed("Invalid Flowcy model catalog.")
        }
        var models: [String: Self] = [:]
        for row in rows {
            guard let id = row["id"]?.stringValue, let provider = row["provider"]?.stringValue else { continue }
            let labels = row["labels"]?.arrayValue?.compactMap(\.stringValue) ?? []
            var model = models[id] ?? Self(modelId: id, alias: row["displayName"]?.stringValue ?? id,
                                           provider: provider, labels: labels)
            let capabilities = row["capability"]?.stringValue.map { [$0] } ?? labels
            model.capabilities = Set((model.capabilities ?? []) + capabilities).sorted()
            models[id] = model
        }
        return models.values.filter { model in MediaGenerationKind.allCases.contains(where: model.supports) }
            .sorted { ($0.alias, $0.id) < ($1.alias, $1.id) }
    }
}

/// Uses the native account token; provider secrets stay on the Flowcy server.
@MainActor
struct FlowcyMediaClient {
    private let accessToken: @MainActor (Bool) async -> String?
    let baseURL: URL

    init(auth: RxAuthService) {
        self.init(baseURL: Self.defaultBaseURL) { await auth.accessToken(forceRefresh: $0) }
    }

    init(baseURL: URL, accessToken: @escaping @MainActor (Bool) async -> String?) {
        self.baseURL = baseURL
        self.accessToken = accessToken
    }

    private static var defaultBaseURL: URL {
        URL(string: "https://www.flowcy.dev/api/v1")!
    }

    func request(_ path: String, queryItems: [URLQueryItem] = [], body: JSONValue? = nil, idempotencyKey: String = UUID().uuidString) async throws -> JSONValue {
        var url = baseURL.appendingPathComponent(path)
        if !queryItems.isEmpty { url.append(queryItems: queryItems) }
        return try await request(url: url, body: body, idempotencyKey: idempotencyKey)
    }

    func optionsSchema(for model: FlowcyMediaModel) async throws -> JSONValue? {
        let url = baseURL.appending(path: "models").appending(component: model.id).appending(path: "schema")
        let schema = try await request(url: url, body: nil, idempotencyKey: nil, allowMissingSchema: true)
        guard !schema.isNull else { return .none }
        return schema
    }

    private func request(url: URL, body: JSONValue?, idempotencyKey: String?, allowMissingSchema: Bool = false) async throws -> JSONValue {
        for refresh in [false, true] {
            try Task.checkCancellation()
            guard let token = await accessToken(refresh) else {
                throw IDEToolError.handlerFailed("Sign in to Flowcy in Settings first.")
            }
            var request = URLRequest(url: url, timeoutInterval: 310)
            request.httpMethod = body == nil ? "GET" : "POST"
            request.httpBody = try body.map { try JSONEncoder().encode($0) }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if body != nil { request.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key") }
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw IDEToolError.handlerFailed("Invalid Flowcy response.") }
            if http.statusCode == 401 && !refresh { continue }
            let payload = try await Self.readResponse(bytes, status: http.statusCode)
            if allowMissingSchema, http.statusCode == 404 { return .null }
            guard (200..<300).contains(http.statusCode) else {
                let error = payload["error"]?.stringValue
                throw IDEToolError.handlerFailed(error ?? "Flowcy media request failed (HTTP \(http.statusCode)).")
            }
            return payload
        }
        throw IDEToolError.handlerFailed("Flowcy sign-in expired.")
    }

    @concurrent nonisolated private static func readResponse(_ bytes: URLSession.AsyncBytes, status: Int) async throws -> JSONValue {
        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard data.count < 48_000_000 else { throw IDEToolError.handlerFailed("Flowcy media response exceeds 48 MB.") }
            data.append(byte)
        }
        if let payload = try? JSONDecoder().decode(JSONValue.self, from: data) { return payload }
        if !(200..<300).contains(status) { return .object([:]) }
        throw IDEToolError.handlerFailed("Flowcy returned an invalid JSON response.")
    }

    func allModels(capability: String? = nil) async throws -> [FlowcyMediaModel] {
        // The public catalog returns one row per capability, with the original labels.
        let response = try await request("models", queryItems: capability.map { [URLQueryItem(name: "capability", value: $0)] } ?? [])
        return try FlowcyMediaModel.catalog(response)
    }
}
