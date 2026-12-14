import Foundation

/// Associates a native backend session ID with the exact provider, configured
/// client, SDK account scope, non-secret account identity, and working directory
/// that created it.
public struct ScopedSessionReference: Codable, Hashable, Sendable {
    public var provider: AgentProvider
    /// Canonical client identifier (`"claude-code"`, `"codex"`, `"antigravity"`,
    /// or the explicit `ACPClientSpec.id`).
    public var clientID: String
    /// SDK `sessionScope` (`nil` for the Default CLI folder; standardized directory
    /// path for a named SDK account).
    public var sessionScope: String?
    /// Optional non-secret provider account identifier (e.g., lowercased email
    /// or account UUID) used to detect login swaps inside the same Default folder.
    public var accountIdentity: String?
    public var nativeSessionID: String
    public var workingDirectory: String
    public var recordedAt: Date

    public init(
        provider: AgentProvider,
        clientID: String,
        sessionScope: String? = nil,
        accountIdentity: String? = nil,
        nativeSessionID: String,
        workingDirectory: String,
        recordedAt: Date = Date()
    ) {
        self.provider = provider
        self.clientID = clientID
        self.sessionScope = sessionScope
        self.accountIdentity = accountIdentity?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.nativeSessionID = nativeSessionID
        self.workingDirectory = Self.normalizePath(workingDirectory)
        self.recordedAt = recordedAt
    }

    public static func normalizePath(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }
}

/// Snapshot of the execution context captured when preparing a request.
public struct SessionExecutionContext: Sendable, Equatable {
    public var provider: AgentProvider
    public var clientID: String
    public var sessionScope: String?
    public var accountIdentity: String?
    public var workingDirectory: String
    public var requiresAuthentication: Bool
    public var isSignedIn: Bool
    public var isClientAvailable: Bool

    public init(
        provider: AgentProvider,
        clientID: String,
        sessionScope: String? = nil,
        accountIdentity: String? = nil,
        workingDirectory: String,
        requiresAuthentication: Bool,
        isSignedIn: Bool,
        isClientAvailable: Bool = true
    ) {
        self.provider = provider
        self.clientID = clientID
        self.sessionScope = sessionScope
        self.accountIdentity = accountIdentity?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.workingDirectory = ScopedSessionReference.normalizePath(workingDirectory)
        self.requiresAuthentication = requiresAuthentication
        self.isSignedIn = isSignedIn
        self.isClientAvailable = isClientAvailable
    }
}

/// Result of checking whether a conversation may automatically resume an
/// existing native session under the current execution context.
public enum SessionContinuityDecision: Sendable, Equatable {
    /// Ownership, client, account scope, and working directory are verified.
    case resume(nativeSessionID: String)
    /// No prior session exists for this provider/client on this thread; start a fresh native session.
    case startFresh
    /// The provider requires sign-in before continuing an authenticated conversation.
    case requiresSignIn
    /// The thread's recorded session belongs to a different account or scope; preserve history without loading it.
    case accountMismatch(expectedIdentity: String?, currentIdentity: String?)
    /// A legacy session exists under Default, but account continuity cannot be verified.
    case unverifiedLegacyOwnership
    /// The thread's original ACP client is missing or disabled; offer configuration recovery instead of falling back.
    case missingACPClient(clientID: String)
}

/// Evaluates whether a thread may safely resume an existing native session.
///
/// Guarantees:
/// - Never silently sends a legacy transcript, native session ID, or prompt to
///   an unverified or mismatched account.
/// - Never falls back to another ACP client when the original client is missing or disabled.
public enum SessionContinuityEvaluator {
    public static func evaluate(
        threadID: String?,
        scopedSessions: [ScopedSessionReference],
        legacyProviderSessionIDs: [String: String],
        recordedACPClientID: String?,
        context: SessionExecutionContext
    ) -> SessionContinuityDecision {
        // Brand-new or pending threads have no prior native session to protect.
        let isExistingThread = threadID.map { !$0.isEmpty && !$0.hasPrefix("pending-") } ?? false

        // ACP requires the exact configured client; never redirect to another client.
        if context.provider == .acp {
            if let expectedClient = recordedACPClientID ?? scopedSessions.last(where: { $0.provider == .acp })?.clientID {
                if !context.isClientAvailable || expectedClient != context.clientID {
                    return .missingACPClient(clientID: expectedClient)
                }
            } else if !context.isClientAvailable {
                return .missingACPClient(clientID: context.clientID)
            }
        } else if !context.isClientAvailable {
            return .requiresSignIn
        }

        if context.requiresAuthentication && !context.isSignedIn {
            return .requiresSignIn
        }

        guard isExistingThread, let threadID else {
            return .startFresh
        }

        // 1. Check scoped session references recorded for this provider & client.
        let providerMatches = scopedSessions.filter {
            $0.provider == context.provider && $0.clientID == context.clientID
        }
        if !providerMatches.isEmpty {
            // Find the latest reference matching the active sessionScope.
            if let sameScope = providerMatches
                .filter({ $0.sessionScope == context.sessionScope })
                .max(by: { $0.recordedAt < $1.recordedAt })
            {
                // Detect login replacement inside the same Default folder (or same scope).
                if let expected = sameScope.accountIdentity, !expected.isEmpty {
                    guard let current = context.accountIdentity, !current.isEmpty else {
                        return .unverifiedLegacyOwnership
                    }
                    guard expected == current else {
                        return .accountMismatch(expectedIdentity: expected, currentIdentity: current)
                    }
                } else if context.requiresAuthentication && context.sessionScope == nil && context.accountIdentity == nil {
                    // Authenticated Default session with no verifiable identity: preserve safety.
                    return .unverifiedLegacyOwnership
                }

                guard sameScope.workingDirectory.isEmpty || sameScope.workingDirectory == context.workingDirectory else {
                    return .startFresh
                }
                return .resume(nativeSessionID: sameScope.nativeSessionID)
            }

            // A session exists for this provider/client under a DIFFERENT account scope.
            let latestOther = providerMatches.max(by: { $0.recordedAt < $1.recordedAt })
            return .accountMismatch(
                expectedIdentity: latestOther?.accountIdentity ?? latestOther?.sessionScope ?? "Default",
                currentIdentity: context.accountIdentity ?? context.sessionScope ?? "Default"
            )
        }

        // 2. Classify legacy `providerSessionIds` (or legacy bare threadID) as Default-scope candidates.
        let legacyCandidate: String?
        if let mapped = legacyProviderSessionIDs[context.provider.rawValue], !mapped.isEmpty {
            legacyCandidate = mapped
        } else if legacyProviderSessionIDs.isEmpty && scopedSessions.isEmpty {
            legacyCandidate = threadID
        } else {
            legacyCandidate = nil
        }

        guard let legacySessionID = legacyCandidate else {
            return .startFresh
        }

        // Legacy sessions belong to the Default scope; never auto-load them under a named account.
        if context.sessionScope != nil {
            return .accountMismatch(expectedIdentity: "Default", currentIdentity: context.accountIdentity ?? context.sessionScope)
        }

        // Authentication-free ACP clients only need matching explicit client availability (verified above).
        if !context.requiresAuthentication {
            return .resume(nativeSessionID: legacySessionID)
        }

        // Authenticated providers under Default require verified account continuity.
        guard let currentIdentity = context.accountIdentity, !currentIdentity.isEmpty else {
            return .unverifiedLegacyOwnership
        }

        return .resume(nativeSessionID: legacySessionID)
    }
}
