import ExtensionFoundation
import Foundation
import RxCodeCore
import RxCodeExtensionBuild
import RxCodeExtensionSDK

typealias ExtensionEnablementHandler = @MainActor @Sendable (_ isEnabled: @MainActor () -> Bool) async throws -> Void

struct ActivatedExtension: Identifiable {
    var id: String { bundleIdentifier }
    var bundleIdentifier: String { identity.bundleIdentifier }
    let identity: AppExtensionIdentity
    let permissionIdentity: String
    let manifest: ExtensionManifest
    let generation: String
    let signingIdentity: ExtensionServiceIdentity
    var requiresDeveloperID: Bool { signingIdentity.developerTeamID != nil }
    let workspace: URL
    let broker: ExtensionBroker
    let project: Project?
    let revalidate: (@MainActor @Sendable () async throws -> Void)?
}
