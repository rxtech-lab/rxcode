import Foundation
import RxCodeExtensionSDK

/// The manifest embedded in both the contributor application and its extension.
public struct ExtensionManifest: Codable, Hashable, Sendable {
    public static let apiVersion = "2.1"
    public static let supportedVersions = ["2.0", apiVersion]
    public static let flowcyCutID = "app.rxlab.extensions.flowcycut"
    public let minimumMacOSVersion: String?

    public struct PlanSection: Codable, Hashable, Sendable {
        public let id: String
        public let title: String
        public let icon: String
        public let handler: String
        public let requiredPermissions: [String]
    }
    public static let resourceName = "RxCodeExtension.json"

    public let id: String
    public let name: String
    public let version: String
    public let pluginAPI: String
    public let readme: String
    public let permissions: [ExtensionPermission]
    public let architectures: [String]?
    public var isCompatible: Bool {
        guard Self.supportedVersions.contains(pluginAPI) else { return false }
        if let minimumMacOSVersion {
            let parts = minimumMacOSVersion.split(separator: ".").compactMap { Int($0) }
            guard (2...3).contains(parts.count), ProcessInfo.processInfo.isOperatingSystemAtLeast(
                .init(majorVersion: parts[0], minorVersion: parts[1], patchVersion: parts.count == 3 ? parts[2] : 0)
            ) else { return false }
        }
        #if arch(arm64)
        return architectures?.contains("arm64") ?? true
        #else
        return architectures?.contains("x86_64") ?? true
        #endif
    }
    public let contributes: Contributions

    public struct Contributions: Codable, Hashable, Sendable {
        public let planSections: [PlanSection]?
        public let tools: [ExtensionChatTool]?
        public let usageProviders: [UsageProvider]?
        public let usageCard: Bool?
        public let usageDetail: Bool?
        public let inspectorPanel: Panel?
        public let settings: Bool?
        public let modelAdapters: [ModelAdapterDeclaration]?

        enum CodingKeys: String, CodingKey {
            case tools, planSections
            case usageProviders = "usage.provider"
            case usageCard = "usage.card"
            case usageDetail = "usage.detail"
            case inspectorPanel = "inspector.panel"
            case settings
            case modelAdapters = "model.adapter"
        }

        public var sceneIDs: Set<String> {
            var scenes = Set<String>()
            if usageCard == true { scenes.insert("usage-card") }
            if usageDetail == true { scenes.insert("usage-detail") }
            if inspectorPanel != nil { scenes.insert("inspector") }
            if settings == true { scenes.insert("settings") }
            return scenes
        }
    }

    public struct UsageProvider: Codable, Hashable, Sendable {
        public let pluginID: String
        public let title: String
        public let authentication: String?
        public let fields: [String: String]?
    }

    public struct Panel: Codable, Hashable, Sendable {
        public let title: String
        public let symbol: String
    }

    /// Only the reserved renderer runs entirely in the host's per-checkout file broker.
    public var isMotionSwiftRenderer: Bool {
        id == "app.rxlab.extensions.motionswift" && contributes.sceneIDs.isEmpty
            && contributes.usageProviders?.isEmpty != false && contributes.modelAdapters?.isEmpty != false
            && contributes.tools?.map(\.handler) == ["motionSwiftRender"]
    }

    public var effectivePermissions: [ExtensionPermission] {
        if contributes.planSections != nil { return permissions }
        let declared = Set(permissions.map(\.id))
        var defaults: [ExtensionPermission.ID] = [.projectRead, .storage]
        if contributes.tools?.contains(where: { $0.requiredPermissions.contains("project.export") }) == true {
            defaults.append(.projectExport)
        }
        return defaults.filter { !declared.contains($0) }
            .map { ExtensionPermission(id: $0) } + permissions
    }

    /// Supply the scene list during activation and the installed provider owners during installation.
    public func validate(
        supportedAPI: String = Self.apiVersion,
        reportedScenes: Set<String>? = nil,
        providerOwners: [String: String] = [:]
    ) throws {
        guard Self.isDNSName(id), id.contains(".") else { throw ValidationError.invalidID }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              version.range(of: #"\A[0-9]+(?:\.[0-9]+)*(?:[-+][0-9A-Za-z.-]+)*\z"#, options: .regularExpression) != nil,
              readme == "README.md" else { throw ValidationError.invalidMetadata }
        guard Self.supportedVersions.contains(pluginAPI), pluginAPI == supportedAPI || supportedAPI == Self.apiVersion else { throw ValidationError.incompatibleAPI(pluginAPI) }
        var seenPermissions = Set<ExtensionPermission.ID>()
        for permission in permissions {
            guard seenPermissions.insert(permission.id).inserted else {
                throw ValidationError.invalidPermission(permission.id)
            }
            try permission.validate()
        }

        if let minimumMacOSVersion {
            guard minimumMacOSVersion.range(of: #"\A[1-9]\d{0,2}\.\d{1,3}(?:\.\d{1,3})?\z"#,
                                             options: .regularExpression) != nil else { throw ValidationError.invalidMetadata }
        }
        if let sections = contributes.planSections {
            guard pluginAPI == "2.1", !sections.isEmpty, contributes.sceneIDs.isEmpty,
                  contributes.usageProviders == nil, contributes.tools == nil, contributes.modelAdapters == nil,
                  seenPermissions == ExtensionPermission.ID.planPermissions else { throw ValidationError.invalidMetadata }
            var names: Set<String> = ["storyboard", "design-studio"]
            for section in sections {
                guard names.insert(section.id).inserted, section.handler == "planVideo",
                      section.id.range(of: #"\A[a-z][a-z0-9-]{0,47}\z"#, options: .regularExpression) != nil,
                      !section.title.isEmpty, !section.icon.isEmpty,
                      Set(section.requiredPermissions) == Set(seenPermissions.map(\.rawValue)),
                      section.requiredPermissions.count == seenPermissions.count,
                      section.id != "plan-video" || id == Self.flowcyCutID else { throw ValidationError.invalidMetadata }
                if let owner = providerOwners["plan:" + section.id], owner != id {
                    throw ValidationError.providerConflict(section.id)
                }
            }
        } else if !seenPermissions.isDisjoint(with: ExtensionPermission.ID.planPermissions) {
            throw ValidationError.invalidMetadata
        }
        if id == Self.flowcyCutID {
            guard contributes.planSections?.map(\.id) == ["plan-video"], architectures == ["arm64"],
                  let minimumMacOSVersion, minimumMacOSVersion.compare("26.2", options: .numeric) != .orderedAscending
            else { throw ValidationError.invalidMetadata }
        }
        if let architectures {
            guard !architectures.isEmpty, Set(architectures).isSubset(of: ["arm64", "x86_64"]) else {
                throw ValidationError.invalidMetadata
            }
        }
        if id == "app.rxlab.extensions.motionswift" {
            guard architectures == ["arm64"], contributes.tools?.contains(where: { $0.handler == "motionSwiftRender" }) == true else {
                throw ValidationError.invalidMetadata
            }
        }
        var names = Set<String>()
        for tool in contributes.tools ?? [] {
            guard names.insert(tool.name).inserted, tool.isValid(extensionID: id),
                  Set(tool.requiredPermissions).isSubset(of: effectivePermissions.map(\.id.rawValue)) else {
                throw ValidationError.invalidMetadata
            }
        }
        var seenProviders = Set<String>()
        for provider in contributes.usageProviders ?? [] {
            guard provider.pluginID.range(of: #"\A[a-z0-9]+(?:-[a-z0-9]+)*\z"#, options: .regularExpression) != nil,
                  !provider.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ValidationError.invalidMetadata
            }
            guard seenProviders.insert(provider.pluginID).inserted,
                  providerOwners[provider.pluginID].map({ $0 == id }) ?? true else {
                throw ValidationError.providerConflict(provider.pluginID)
            }
        }

        for adapter in contributes.modelAdapters ?? [] {
            guard !(adapter.models ?? []).isEmpty || adapter.family?.isEmpty == false,
                  adapter.revisions?.isEmpty != true, !adapter.tasks.isEmpty, !adapter.engine.isEmpty,
                  !adapter.engineVersions.isEmpty else { throw ValidationError.invalidMetadata }
        }

        if let reportedScenes, reportedScenes != contributes.sceneIDs { throw ValidationError.sceneMismatch }
    }

    static func isDNSName(_ name: String) -> Bool {
        guard name.utf8.count <= 253 else { return false }
        return name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            guard let first = label.utf8.first, let last = label.utf8.last,
                  first != 45, last != 45, label.utf8.count <= 63 else { return false }
            return label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }
    }

    public enum ValidationError: Error, Equatable, LocalizedError {
        case invalidID, invalidMetadata, sceneMismatch
        case incompatibleAPI(String), providerConflict(String), invalidPermission(ExtensionPermission.ID)

        public var errorDescription: String? {
            switch self {
            case .invalidID: "The extension ID must be a lowercase reverse-DNS name."
            case .invalidMetadata: "The extension manifest contains invalid metadata."
            case .sceneMismatch: "The extension's scenes differ from its manifest."
            case .incompatibleAPI(let api): "The extension requires plugin API \(api)."
            case .providerConflict(let id): "Another provider already claims \(id)."
            case .invalidPermission(let id): "Invalid scope or duplicate declaration for \(id.rawValue)."
            }
        }
    }
}
