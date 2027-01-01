import CryptoKit
import Foundation
import RxCodeExtensionSDK

public struct PlanVideoSettings: Codable, Hashable, Sendable {
    public enum Style: String, Codable, CaseIterable, Sendable {
        case technical = "Technical", editorial = "Editorial", walkthrough = "Product walkthrough"
    }
    public enum Length: String, Codable, CaseIterable, Sendable {
        case short = "Short", medium = "Medium", long = "Long"
        public var guidance: String {
            switch self {
            case .short: "Concisely explain the central idea and most important outcome."
            case .medium: "Explain the main flow, architecture and important decisions."
            case .long: "Explore reasoning, implementation stages, trade-offs and verification in depth."
            }
        }
    }
    public static let voices = ["en-US": "en-US-JennyNeural", "zh-CN": "zh-CN-XiaoxiaoNeural",
                                "ja-JP": "ja-JP-NanamiNeural", "es-ES": "es-ES-ElviraNeural",
                                "fr-FR": "fr-FR-DeniseNeural", "de-DE": "de-DE-KatjaNeural"]
    public var selection: PlanAgentSelection?
    public var style = Style.technical
    public var length = Length.medium
    public var language = "en-US"
    public var voiceOverride: String?
    public var voice: String { voiceOverride ?? Self.voices[language] ?? "" }
    public init() {}
}

public struct PlanVideoFailure: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Wire format of Flowcy's authenticated speech and model catalog endpoints.
public enum PlanSpeechResponse {
    public struct Model: Decodable, Sendable {
        public struct Price: Decodable, Sendable {
            public let unit: String
            public let usd: Double
        }
        public let id: String
        public let mediaPrice: Price?
        public var perThousand: Double? {
            guard let price = mediaPrice, price.unit == "characters", price.usd >= 0 else { return nil }
            return price.usd * 1_000
        }
    }

    public static func model(_ data: Data, voice: String) throws -> Model {
        struct Catalog: Decodable { let models: [Model] }
        let id = voice.localizedCaseInsensitiveContains("DragonHD") ? "azure-hd-tts" : "azure-neural-tts"
        let catalog = try JSONDecoder().decode(Catalog.self, from: data)
        guard let model = catalog.models.first(where: { $0.id == id }) else {
            throw PlanVideoFailure("The selected speech model is unavailable. Check the Flowcy catalog.")
        }
        return model
    }

    public static func audio(_ data: Data) throws -> Data {
        struct Audio: Decodable {
            let bytes: Data
            let mime: String
            enum CodingKeys: String, CodingKey {
                case bytes = "audio_base64", mime = "mime_type"
            }
        }
        let result = try JSONDecoder().decode(Audio.self, from: data)
        guard result.mime.hasPrefix("audio/mpeg"), !result.bytes.isEmpty else {
            throw PlanVideoFailure("Flowcy returned an invalid narration track.")
        }
        return result.bytes
    }
}

public struct PlanVideoDocument: Codable, Sendable {
    public struct Scene: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable { case opening, journey, architecture, process, comparison, closing }
        public enum Motion: String, Codable, Sendable { case flow, rise, reveal }
        public let kind: Kind
        public let title: String
        public let labels: [String]
        public let narration: String
        public let motion: Motion
    }
    public let scenes: [Scene]

    public static func checked(_ data: Data) throws -> Self {
        guard data.count <= 512_000, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object.count == 1, let rows = object["scenes"] as? [[String: Any]], (1...100).contains(rows.count),
              rows.allSatisfy({ $0.count == 5 }), let value = try? JSONDecoder().decode(Self.self, from: data)
        else { throw PlanVideoFailure("Use 1–100 scenes with only kind, title, labels, narration and motion. No scripts or assets.") }
        func fits(_ text: String, limit: Int) -> Bool {
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.unicodeScalars.count <= limit
                && text.rangeOfCharacter(from: .controlCharacters) == nil
        }
        for (i, scene) in value.scenes.enumerated() {
            guard fits(scene.title, limit: 30), fits(scene.narration, limit: 140),
                  (1...3).contains(scene.labels.count), scene.labels.allSatisfy({ fits($0, limit: 13) })
            else { throw PlanVideoFailure("Scene \(i + 1) overflows. Use a title up to 30 characters, 1–3 labels up to 13 each and narration up to 140.") }
        }
        return value
    }

    public func checkEdit(of original: Self, scene index: Int) throws {
        guard scenes.indices.contains(index), original.scenes.count == scenes.count,
              scenes.indices.allSatisfy({ $0 == index || scenes[$0] == original.scenes[$0] }) else {
            throw PlanVideoFailure("Keep every scene except scene \(index + 1) unchanged and in its original position.")
        }
    }

    /// Encode only typed data into the trusted, signed composition.
    public func composition(template: String, frames: [Int], style: PlanVideoSettings.Style) throws -> Data {
        guard frames.count == scenes.count, frames.allSatisfy({ (1...18000).contains($0) }),
              template.components(separatedBy: "/*PLAN_DATA*/").count == 2 else { throw PlanVideoFailure("Invalid timing or template.") }
        struct Input: Encodable { let scenes: [Scene]; let frames: [Int]; let style: String }
        let input = try JSONEncoder().encode(Input(scenes: scenes, frames: frames, style: style.rawValue))
        return Data(template.replacingOccurrences(of: "/*PLAN_DATA*/", with: String(decoding: input, as: UTF8.self)).utf8)
    }
}

/// Persist the intent before crossing a billing boundary. A missing receipt
/// after submission is ambiguous even if cancellation was requested.
public actor PlanVideoLedger {
    public struct Approval: Codable, Sendable {
        public let id: UUID
        public let plan: UUID
        public let revision: UUID
        public let settings: PlanVideoSettings
        public let account: String
        public let session: UUID
        public let source: String
        public let instructions: String
        public let created: Date
        public let provider: String
        public let section: String
        public let fingerprint: String
        public let editedScene: Int?
        public init(plan: UUID, revision: UUID, settings: PlanVideoSettings, account: String, session: UUID,
                    source: String, instructions: String, editedScene: Int? = nil) {
            self.editedScene = editedScene
            self.id = UUID()
            self.plan = plan
            self.revision = revision
            self.settings = settings
            self.account = PlanVideoLedger.digest(Data(account.utf8))
            self.session = session
            self.source = source
            self.instructions = instructions
            self.created = Date()
            self.provider = ExtensionManifest.flowcyCutID
            self.section = "plan-video"
            self.fingerprint = PlanVideoLedger.digest(Data(source.utf8))
        }
    }

    public enum State: String, Codable, Sendable {
        case prepared, submitting, completed, unknown, cancelled, rejected
    }
    public struct Receipt: Codable, Sendable {
        public let id: UUID
        public let account: String
        public let provider: String
        public let model: String
        public let input: String
        public var state: State
    }
    public nonisolated static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    public nonisolated let folder: URL
    public nonisolated let approval: Approval
    /// Block common pasted credentials before saving an approval or contacting a model.
    /// The disclosure still shows the complete input for human review.
    public static func checkSource(_ source: String) throws {
        let credential = #"(?i)-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----|\b(?:sk-(?:proj-)?|gh[pousr]_|github_pat_|fext_)[A-Za-z0-9_-]{20,}|\bBearer[ \t]+[a-z0-9._~+/=-]{20,}|\b(?:api[_-]?key|access[_-]?token|refresh[_-]?token|password|client_secret)["']?\s*[:=]\s*["']?[A-Za-z0-9._~+/=-]{12,}"#
        guard source.range(of: credential, options: .regularExpression) == nil else {
            throw PlanVideoFailure("Remove the apparent credential from the plan or brief before generating a video.")
        }
    }

    public init(root: URL, approval: Approval) throws {
        try Self.checkSource(approval.source)
        try Self.checkSource(approval.instructions)
        self.approval = approval
        folder = root.appending(path: approval.plan.uuidString + "/" + approval.account + "/" + approval.id.uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = folder.appending(path: "approval.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(approval)
        if FileManager.default.fileExists(atPath: url.path) {
            guard try Data(contentsOf: url) == data else { throw PlanVideoFailure("Approval has changed.") }
        } else { try data.write(to: url, options: .atomic) }
    }

    /// The receipt and bytes are durable before the renderer gets its copy.
    /// Recover this narrow crash window without submitting speech again.
    public static func savedSpeech(in folder: URL, account: String, index: Int, input: Data) throws -> Data? {
        guard folder.deletingLastPathComponent().lastPathComponent == account else { return nil }
        let receiptURL = folder.appending(path: "speech-\(index).json")
        guard FileManager.default.fileExists(atPath: receiptURL.path) else { return nil }
        let receipt = try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: receiptURL))
        guard receipt.account == account, receipt.provider == "flowcy", receipt.input == digest(input),
              receipt.state == .completed else { return nil }
        return try Data(contentsOf: folder.appending(path: "speech-\(index).data"))
    }

    public static let unknown = "Remote status unknown. Usage may already have occurred. Generate again only if you approve possible duplicate charges."
    public func perform(index: Int, speech: Bool, input: Data,
                        authorize: @Sendable () async throws -> Void,
                        submit: @Sendable (UUID) async throws -> Data) async throws -> Data {
        guard (speech ? 0..<100 : 0..<3).contains(index), let agent = approval.settings.selection else {
            throw PlanVideoFailure("This operation is outside the approval.")
        }
        try await authorize()
        let key = (speech ? "speech-" : "direction-") + String(index)
        let record = folder.appending(path: key + ".json")
        let result = folder.appending(path: key + ".data")
        let hash = Self.digest(input)
        var receipt = Receipt(id: UUID(), account: approval.account, provider: speech ? "flowcy" : agent.providerID,
                              model: speech ? approval.settings.voice : agent.modelID, input: hash, state: .prepared)
        func write(_ state: State) throws {
            receipt.state = state
            try JSONEncoder().encode(receipt).write(to: record, options: .atomic)
        }
        if FileManager.default.fileExists(atPath: record.path) {
            receipt = try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: record))
            guard receipt.input == hash else { throw PlanVideoFailure("The approved request has changed.") }
            if receipt.state == .completed { return try Data(contentsOf: result) }
            guard receipt.state == .prepared || receipt.state == .rejected else { throw PlanVideoFailure(Self.unknown) }
        }
        try write(.prepared)
        try Task.checkCancellation()
        try write(.submitting)
        do {
            let data = try await submit(receipt.id)
            try await authorize()
            try Task.checkCancellation()
            try data.write(to: result, options: .atomic)
            try write(.completed)
            return data
        } catch {
            try? write(.unknown)
            throw PlanVideoFailure(Self.unknown + " " + error.localizedDescription)
        }
    }
}
