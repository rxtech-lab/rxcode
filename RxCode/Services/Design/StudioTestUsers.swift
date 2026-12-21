import CommonCrypto
import CryptoKit
import Foundation

/// Account credentials are local fixtures. Only profiles cross the preview boundary.
nonisolated final class StudioTestUsers {
    private struct Account: Codable {
        let id: UUID
        var username: String
        var avatar: String?
        var salt: Data
        var digest: Data
        var revision: UUID

        var profile: [String: String] {
            var value = ["id": id.uuidString, "username": username]
            value["avatar"] = avatar
            return value
        }
        var editable: [String: String] { profile.merging(["revision": revision.uuidString]) { _, new in new } }
    }

    private let file: URL
    private var signedIn: [UUID: UUID] = [:]
    init(directory: URL) { file = directory.appending(path: "accounts.json") }

    func end(_ session: UUID) { signedIn[session] = nil }
    func invalidateAll() { signedIn.removeAll() }

    func seedVerification(in directory: URL) throws {
        if FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.copyItem(at: file, to: directory.appending(path: file.lastPathComponent))
        }
    }

    private func hash(_ password: String, salt: Data) throws -> Data {
        guard !password.isEmpty, password.utf8.count <= 1024 else {
            throw StudioServiceError("Use a password of 1–1024 bytes.")
        }
        var output = [UInt8](repeating: 0, count: 32)
        let result = password.withCString { bytes in
            salt.withUnsafeBytes { buffer in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), bytes, password.utf8.count,
                                     buffer.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600_000, &output, 32)
            }
        }
        guard result == kCCSuccess else { throw StudioServiceError("Could not protect the password.") }
        return Data(output)
    }

    func perform(_ op: String, _ args: [String: Any], session: UUID?) throws -> Any {
        var accounts = FileManager.default.fileExists(atPath: file.path)
            ? try JSONDecoder().decode([Account].self, from: Data(contentsOf: file)) : []
        let name = (args["username"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let password = args["password"] as? String ?? ""
        let matching = accounts.first { $0.username.caseInsensitiveCompare(name) == .orderedSame }
        if let session {
            switch op {
            case "users.signIn":
                end(session)
                guard let account = matching, !password.isEmpty,
                      try hash(password, salt: account.salt) == account.digest else {
                    throw StudioServiceError("Incorrect username or password.", code: "invalidCredentials")
                }
                signedIn[session] = account.id
                return account.profile
            case "users.current":
                guard let account = accounts.first(where: { $0.id == signedIn[session] }) else {
                    throw StudioServiceError("Sign in again.", code: "expiredSession")
                }
                return account.profile
            case "users.signOut":
                end(session)
                return true
            default: throw StudioServiceError("Unknown sign-in operation.")
            }
        }

        if op == "users.list" { return accounts.map(\.editable) }
        let index = accounts.firstIndex { $0.id.uuidString == args["id"] as? String }
        if op == "users.update" || op == "users.delete" {
            guard let index, accounts[index].revision.uuidString == args["revision"] as? String else {
                throw StudioServiceError("This account changed. Reopen it to continue.", code: "stale")
            }
        }
        var invalidated: UUID?
        switch op {
        case "users.create", "users.update":
            guard !name.isEmpty, name.count <= 100 else { throw StudioServiceError("Enter a username of 1–100 characters.") }
            let existing = op == "users.update" ? index : nil
            guard matching == nil || matching?.id == existing.map({ accounts[$0].id }) else {
                throw StudioServiceError("That username is already in use.")
            }
            var account = existing.map { accounts[$0] } ?? Account(id: UUID(), username: name, salt: Data(), digest: Data(), revision: UUID())
            account.username = name
            account.revision = UUID()
            if existing == nil || !password.isEmpty {
                account.salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
                account.digest = try hash(password, salt: account.salt)
                invalidated = account.id
            }
            if let avatar = args["avatar"] as? String {
                guard avatar.hasPrefix("data:image/png;base64,"), avatar.utf8.count <= 350_000 else {
                    throw StudioServiceError("Choose a smaller avatar.")
                }
                account.avatar = avatar
            } else { account.avatar = nil }
            if let existing { accounts[existing] = account } else { accounts.append(account) }
        case "users.delete":
            guard let index else { throw StudioServiceError("Account missing.") }
            invalidated = accounts.remove(at: index).id
        case "users.reset": accounts = []
        default: throw StudioServiceError("Unknown account operation.")
        }
        try JSONEncoder().encode(accounts).write(to: file, options: .atomic)
        if op == "users.reset" { invalidateAll() }
        if let invalidated { signedIn = signedIn.filter { $0.value != invalidated } }
        return true
    }
}
