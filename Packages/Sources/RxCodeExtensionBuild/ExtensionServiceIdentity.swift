#if os(macOS)
import Foundation
import Security

/// The Flowcy release signature covers the archive and service code hashes. The team comes from
/// that service's signature, never from the catalog's publisher display name.
public struct ExtensionServiceIdentity: Sendable {
    public let identifier: String
    public let codeHash: Data
    public let developerTeamID: String?
    public let sceneRequirement: String

    public static func verify(in container: URL, requiresDeveloperID: Bool) throws -> Self {
        let service = container.appending(path: "Contents/Extensions/Service.appex")
        let product = try staticCode(at: container)
        let executable = try staticCode(at: service)
        let info = try ExtensionCompiler.signingInformation(of: executable)
        guard let identifier = info[kSecCodeInfoIdentifier as String] as? String,
              let hash = info[kSecCodeInfoUnique as String] as? Data, hash.count == 20 else {
            throw ExtensionBuildError("Cannot identify the signed extension executable.")
        }
        let developer = requiresDeveloperID ? try DeveloperID(teamID: info[kSecCodeInfoTeamIdentifier as String] as? String) : nil
        try verifySignatures(container: product, service: executable, developer: developer)
        return Self(identifier: identifier, codeHash: hash, developerTeamID: developer?.teamID,
                    sceneRequirement: sceneRequirement(hash: hash, developer: developer))
    }

    static func staticCode(at url: URL) throws -> SecStaticCode {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else {
            throw ExtensionBuildError("Cannot read the signature of \(url.lastPathComponent).")
        }
        return code
    }

    struct DeveloperID {
        let teamID: String

        init(teamID: String?) throws {
            guard let teamID, teamID.range(of: #"\A[A-Z0-9]{10}\z"#, options: .regularExpression) != nil else {
                throw ExtensionBuildError("The extension has no valid Apple signing team.")
            }
            self.teamID = teamID
        }

        var requirement: String {
            #"anchor apple generic and certificate leaf[subject.OU] = "\#(teamID)" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"#
        }
    }

    static func verifySignatures(container: SecStaticCode, service: SecStaticCode, developer: DeveloperID?) throws {
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures)
        var requirement: SecRequirement?
        if let developer {
            guard SecRequirementCreateWithString(developer.requirement as CFString, [], &requirement) == errSecSuccess,
                  let requirement, SecStaticCodeCheckValidity(service, flags, requirement) == errSecSuccess else {
                throw ExtensionBuildError("The service requires a valid Developer ID Application signature.")
            }
        }
        guard SecStaticCodeCheckValidity(container, flags, requirement) == errSecSuccess else {
            throw ExtensionBuildError(developer == nil
                ? "The contributor app or an embedded component has an invalid code signature."
                : "The container must have a valid Developer ID Application signature from the service's Apple team.")
        }
    }

    static func sceneRequirement(hash: Data, developer: DeveloperID?) -> String {
        let digest = hash.map { String(format: "%02x", $0) }.joined()
        return "cdhash H\"\(digest)\"" + (developer.map { " and " + $0.requirement } ?? "")
    }
}
#endif
