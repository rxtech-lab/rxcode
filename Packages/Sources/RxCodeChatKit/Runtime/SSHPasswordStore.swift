#if os(macOS)
    import Foundation
    import LocalAuthentication
    import Security

    nonisolated struct SSHPromptReply: Sendable, Equatable {
        let value: String
        let saveInKeychain: Bool

        init(_ value: String, saveInKeychain: Bool = false) {
            self.value = value
            self.saveInKeychain = saveInKeychain
        }
    }

    /// Coordinates SSH sign-in with Keychain + Touch ID password autofill,
    /// graceful fallback when Touch ID is cancelled or a saved password is
    /// rejected, and saving only after authentication succeeds.
    nonisolated enum SSHPasswordAuthenticator {
        static func signIn(
            _ server: SSHConnection,
            store: any SSHPasswordStoring,
            reason: String? = nil,
            onUnlocking: @escaping @MainActor @Sendable () -> Void = {},
            prompt: @escaping @MainActor @Sendable (SSHSignInPrompt, String?) async -> SSHPromptReply?,
            runSignIn: (@Sendable (@escaping @MainActor @Sendable (SSHSignInPrompt) async -> String?) async throws -> Void)? = nil
        ) async throws {
            let execute: @Sendable (@escaping @MainActor @Sendable (SSHSignInPrompt) async -> String?) async throws -> Void =
                runSignIn ?? { answer in try await server.signIn(answer: answer) }

            guard server.method == .password else {
                try await execute { question in
                    await prompt(question, nil)?.value
                }
                return
            }

            let account = server.passwordAccount
            let unlockReason = reason ?? "sign in to \(server.address) over SSH"
            var allowSaved = store.hasPassword(for: account)
            var note: String?

            while true {
                let state = AttemptState()
                let canTrySaved = allowSaved
                let currentNote = note
                do {
                    try await execute { question in
                        guard !Task.isCancelled else { return nil }
                        if question == .password, canTrySaved, !state.triedSaved {
                            state.triedSaved = true
                            onUnlocking()
                            do {
                                if let saved = try await store.load(for: account, reason: unlockReason) {
                                    state.usedSavedPassword = true
                                    return saved
                                }
                            } catch SSHPasswordError.authenticationCancelled {
                                let fallbackNote = store.canUseTouchID
                                    ? "Touch ID was cancelled. Enter your server password or cancel."
                                    : "Keychain unlock was cancelled. Enter your server password or cancel."
                                guard let reply = await prompt(question, fallbackNote) else { return nil }
                                if reply.saveInKeychain {
                                    state.pendingPasswordToSave = reply.value
                                }
                                return reply.value
                            } catch {
                                let fallbackNote = "Couldn’t unlock the saved password. Enter your server password to continue."
                                guard let reply = await prompt(question, fallbackNote) else { return nil }
                                if reply.saveInKeychain {
                                    state.pendingPasswordToSave = reply.value
                                }
                                return reply.value
                            }
                        }

                        guard let reply = await prompt(question, question == .password ? currentNote : nil) else {
                            return nil
                        }
                        if question == .password && reply.saveInKeychain {
                            state.pendingPasswordToSave = reply.value
                        }
                        return reply.value
                    }

                    if let password = state.pendingPasswordToSave {
                        try? store.save(password, for: account)
                    }
                    return
                } catch is SSHAuthenticationRejectedError where state.usedSavedPassword {
                    allowSaved = false
                    note = "The saved password didn’t work. Enter your password to update it."
                }
            }
        }

        private final class AttemptState: @unchecked Sendable {
            var triedSaved = false
            var usedSavedPassword = false
            var pendingPasswordToSave: String?
        }
    }

    nonisolated enum SSHPasswordError: LocalizedError, Equatable, Sendable {
        case authenticationCancelled
        case keychainFailed(OSStatus)

        var errorDescription: String? {
            switch self {
            case .authenticationCancelled:
                "Authentication was cancelled."
            case .keychainFailed(let status):
                "Couldn’t access Keychain (\(status))."
            }
        }
    }

    nonisolated protocol SSHPasswordStoring: Sendable {
        var canUseTouchID: Bool { get }
        func hasPassword(for account: String) -> Bool
        func save(_ password: String, for account: String) throws
        func load(for account: String, reason: String) async throws -> String?
        func delete(for account: String)
    }

    /// Stores SSH passwords in macOS Keychain protected by Touch ID (or device
    /// password / Apple Watch fallback via `.userPresence`). Uses the Data
    /// Protection Keychain when entitlements allow it, falling back to the
    /// standard Keychain gated by `LAContext` otherwise.
    nonisolated struct KeychainSSHPasswordStore: SSHPasswordStoring {
        static let shared = KeychainSSHPasswordStore()
        static let defaultService = "app.rxlab.rxcode.runtime.ssh.password"

        let service: String

        init(service: String = defaultService) {
            self.service = service
        }

        var canUseTouchID: Bool {
            let context = LAContext()
            var error: NSError?
            return context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
                && context.biometryType == .touchID
        }

        func hasPassword(for account: String) -> Bool {
            let nonInteractive = LAContext()
            nonInteractive.interactionNotAllowed = true
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecUseDataProtectionKeychain as String: true,
                kSecReturnAttributes as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
                kSecUseAuthenticationContext as String: nonInteractive,
            ]
            let status = SecItemCopyMatching(query as CFDictionary, nil)
            if status == errSecSuccess || status == errSecInteractionNotAllowed {
                return true
            }
            if status == errSecMissingEntitlement {
                return hasLegacyPassword(for: account)
            }
            return false
        }

        func save(_ password: String, for account: String) throws {
            let data = Data(password.utf8)
            var accessError: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(
                kCFAllocatorDefault,
                kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                .userPresence,
                &accessError
            ) else {
                throw SSHPasswordError.keychainFailed(errSecParam)
            }

            let deleteQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecUseDataProtectionKeychain as String: true,
            ]
            let deleteStatus = SecItemDelete(deleteQuery as CFDictionary)
            if deleteStatus != errSecMissingEntitlement {
                let addQuery: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: service,
                    kSecAttrAccount as String: account,
                    kSecAttrLabel as String: "RxCode SSH Password (\(account))",
                    kSecUseDataProtectionKeychain as String: true,
                    kSecAttrAccessControl as String: access,
                    kSecValueData as String: data,
                ]
                let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
                if addStatus == errSecSuccess {
                    return
                }
                if addStatus != errSecMissingEntitlement {
                    throw SSHPasswordError.keychainFailed(addStatus)
                }
            }

            try saveLegacy(data, for: account)
        }

        func load(for account: String, reason: String) async throws -> String? {
            let box = AuthContextBox(reason: reason)
            let service = self.service

            let outcome: LoadOutcome = try await withTaskCancellationHandler {
                try await Task.detached(priority: .userInitiated) {
                    let query: [String: Any] = [
                        kSecClass as String: kSecClassGenericPassword,
                        kSecAttrService as String: service,
                        kSecAttrAccount as String: account,
                        kSecUseDataProtectionKeychain as String: true,
                        kSecReturnData as String: true,
                        kSecMatchLimit as String: kSecMatchLimitOne,
                        kSecUseAuthenticationContext as String: box.context,
                    ]
                    var item: CFTypeRef?
                    let status = SecItemCopyMatching(query as CFDictionary, &item)
                    switch status {
                    case errSecSuccess:
                        guard let data = item as? Data else { return .notFound }
                        return .found(String(decoding: data, as: UTF8.self))
                    case errSecItemNotFound:
                        return .notFound
                    case errSecMissingEntitlement:
                        return .missingEntitlement
                    case errSecUserCanceled, errSecAuthFailed:
                        throw SSHPasswordError.authenticationCancelled
                    default:
                        throw SSHPasswordError.keychainFailed(status)
                    }
                }.value
            } onCancel: {
                box.invalidate()
            }

            switch outcome {
            case .found(let password):
                return password
            case .notFound:
                return nil
            case .missingEntitlement:
                return try await loadLegacy(for: account, reason: reason)
            }
        }

        func delete(for account: String) {
            let dataProtectionQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecUseDataProtectionKeychain as String: true,
            ]
            SecItemDelete(dataProtectionQuery as CFDictionary)

            let legacyQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
            ]
            SecItemDelete(legacyQuery as CFDictionary)
        }

        // MARK: - Legacy Keychain Fallback (unsigned / ad-hoc builds)

        private func hasLegacyPassword(for account: String) -> Bool {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecReturnAttributes as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
        }

        private func saveLegacy(_ data: Data, for account: String) throws {
            let deleteQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
            ]
            SecItemDelete(deleteQuery as CFDictionary)

            let addQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecAttrLabel as String: "RxCode SSH Password (\(account))",
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                kSecValueData as String: data,
            ]
            let status = SecItemAdd(addQuery as CFDictionary, nil)
            guard status == errSecSuccess else {
                throw SSHPasswordError.keychainFailed(status)
            }
        }

        private func loadLegacy(for account: String, reason: String) async throws -> String? {
            guard hasLegacyPassword(for: account) else { return nil }
            let box = AuthContextBox(reason: reason)
            try await withTaskCancellationHandler {
                try await box.evaluate(reason: reason)
            } onCancel: {
                box.invalidate()
            }
            try Task.checkCancellation()

            let service = self.service
            return try await Task.detached(priority: .userInitiated) {
                let query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: service,
                    kSecAttrAccount as String: account,
                    kSecReturnData as String: true,
                    kSecMatchLimit as String: kSecMatchLimitOne,
                ]
                var item: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &item)
                switch status {
                case errSecSuccess:
                    guard let data = item as? Data else { return nil }
                    return String(decoding: data, as: UTF8.self)
                case errSecItemNotFound:
                    return nil
                case errSecUserCanceled, errSecAuthFailed:
                    throw SSHPasswordError.authenticationCancelled
                default:
                    throw SSHPasswordError.keychainFailed(status)
                }
            }.value
        }

        private enum LoadOutcome: Sendable {
            case found(String)
            case notFound
            case missingEntitlement
        }

        private final class AuthContextBox: @unchecked Sendable {
            let context = LAContext()

            init(reason: String) {
                context.localizedReason = reason
                context.localizedFallbackTitle = "Use Password"
            }

            func evaluate(reason: String) async throws {
                do {
                    let allowed = try await context.evaluatePolicy(
                        .deviceOwnerAuthentication,
                        localizedReason: reason
                    )
                    if !allowed {
                        throw SSHPasswordError.authenticationCancelled
                    }
                } catch let error as LAError {
                    switch error.code {
                    case .userCancel, .appCancel, .systemCancel, .userFallback, .authenticationFailed:
                        throw SSHPasswordError.authenticationCancelled
                    default:
                        throw error
                    }
                }
            }

            func invalidate() {
                context.invalidate()
            }
        }
    }
#endif
