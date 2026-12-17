import Foundation
import RxCodeExtensionDistribution

public enum ExtensionFeatures {
    public static var isV2Enabled: Bool {
        #if DEBUG
        debugV2Enabled(in: .standard)
        #elseif RXCODE_EXTENSION_RELEASE_GATE
        true
        #else
        ExtensionProductionTrust.bundled != nil
        #endif
    }

    #if DEBUG
    static func debugV2Enabled(in defaults: UserDefaults) -> Bool {
        let key = "RxCodeExtensionAPI2"
        return defaults.object(forKey: key) == nil || defaults.bool(forKey: key)
    }
    #endif
}
