import Foundation

/// This resource ships inside the signed application. Empty pins disable production distribution.
public struct ExtensionProductionTrust: Decodable, Sendable {
    public enum AppleSigning: String, Decodable, Sendable { case adHoc, developerID }
    public let appleSigning: AppleSigning
    public let active: String
    public let backup: String
    public let flowcyCut: String?
    public let motionSwift: String?
    public let keys: [String: Data]
    public let revocationKey: Data

    var valid: Bool {
        let ids = [active, backup] + [motionSwift, flowcyCut].compactMap { $0 }
        let publicKeys = Array(keys.values) + [revocationKey]
        return ids.allSatisfy { !$0.isEmpty } && keys.count == ids.count && Set(keys.keys) == Set(ids)
            && publicKeys.allSatisfy { $0.count == 32 } && Set(publicKeys).count == publicKeys.count
    }

    func permits(keyID: String, extensionID: String) -> Bool {
        if extensionID == "app.rxlab.extensions.flowcycut" { return keyID == flowcyCut }
        if keyID == flowcyCut { return false }
        guard let motionSwift else { return true }
        return (keyID == motionSwift) == (extensionID == "app.rxlab.extensions.motionswift")
    }

    public static let bundled: Self? = {
        guard let url = Bundle.module.url(forResource: "production-trust", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let pins = try? JSONDecoder().decode(Self.self, from: data),
              pins.valid else { return nil }
        return pins
    }()
}
