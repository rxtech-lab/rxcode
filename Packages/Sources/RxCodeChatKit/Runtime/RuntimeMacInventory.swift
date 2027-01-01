import RuntimeProtocol
import RxCodeCore
import SwiftUI

/// A local suggestion never contains a Mac account, a server configuration or skill instructions.
public struct RuntimeMacItem: Identifiable, Sendable {
    public let id: String
    let name: String
    let slug: String?
    let icon: URL?
    let provider: RuntimeProvider?
    let manual: Bool

    public init(id: String, name: String, slug: String? = nil, icon: URL? = nil,
                provider: RuntimeProvider? = nil, manual: Bool = false) {
        self.id = id
        self.name = name
        self.slug = slug
        self.icon = icon
        self.provider = provider
        self.manual = manual
    }

    func missing(from resources: [RuntimeResource]) -> Bool {
        !resources.contains {
            $0.name.caseInsensitiveCompare(name) == .orderedSame || (slug != nil && $0.marketplaceSlug == slug)
        }
    }
}

@MainActor
public protocol RuntimeMacSource: Sendable {
    func items(for kind: RuntimeResource.Kind?) async throws -> [RuntimeMacItem]
    func copySheet(machineID: String, kind: RuntimeResource.Kind, sourceID: String) -> AnyView
}

extension EnvironmentValues {
    @Entry public var runtimeMacInventory: (any RuntimeMacSource)? = nil
}

extension RuntimeCatalog {
    func suggestions(_ local: [RuntimeMacItem], installed: [RuntimeClient]) -> [RuntimeProvider] {
        func canonical(_ provider: RuntimeProvider) -> RuntimeProvider {
            switch provider {
            case .opencode, .acp("opencode-v2"): .acp("opencode")
            case .acp("gemini-cli"): .acp("gemini")
            case _ where provider.isAntigravity: .acp("antigravity")
            default: provider
            }
        }
        let wanted = Set(local.compactMap(\.provider).map(canonical))
            .subtracting(installed.map { canonical($0.id) })
        var seen = Set<RuntimeProvider>()
        return (Self.npmProviders + entries.map { .acp($0.id) }).filter {
            wanted.contains(canonical($0)) && seen.insert(canonical($0)).inserted
        }
    }
}
