import Foundation
import RxCodeCore
import Testing

@Suite("Session continuity and account separation")
struct SessionContinuityTests {
    let cwd = "/tmp/workspace/project"

    @Test func sameVerifiedAccountResumesExistingSession() {
        let ref = ScopedSessionReference(
            provider: .claudeCode,
            clientID: "claude-code",
            sessionScope: "/accounts/a",
            accountIdentity: "alice@example.com",
            nativeSessionID: "sess-a",
            workingDirectory: cwd
        )
        let decision = SessionContinuityEvaluator.evaluate(
            threadID: "thread-1",
            scopedSessions: [ref],
            legacyProviderSessionIDs: [:],
            recordedACPClientID: nil,
            context: SessionExecutionContext(
                provider: .claudeCode,
                clientID: "claude-code",
                sessionScope: "/accounts/a",
                accountIdentity: "Alice@Example.com",
                workingDirectory: cwd,
                requiresAuthentication: true,
                isSignedIn: true
            )
        )
        #expect(decision == .resume(nativeSessionID: "sess-a"))
    }

    @Test func differentAccountDoesNotLoadOtherAccountsSession() {
        let ref = ScopedSessionReference(
            provider: .codex,
            clientID: "codex",
            sessionScope: "/accounts/a",
            accountIdentity: "alice@example.com",
            nativeSessionID: "sess-a",
            workingDirectory: cwd
        )
        let decision = SessionContinuityEvaluator.evaluate(
            threadID: "thread-1",
            scopedSessions: [ref],
            legacyProviderSessionIDs: [:],
            recordedACPClientID: nil,
            context: SessionExecutionContext(
                provider: .codex,
                clientID: "codex",
                sessionScope: "/accounts/b",
                accountIdentity: "bob@example.com",
                workingDirectory: cwd,
                requiresAuthentication: true,
                isSignedIn: true
            )
        )
        #expect(decision == .accountMismatch(expectedIdentity: "alice@example.com", currentIdentity: "bob@example.com"))
    }

    @Test func replacingAccountInsideSameDefaultFolderPreventsAutoContinuation() {
        let ref = ScopedSessionReference(
            provider: .claudeCode,
            clientID: "claude-code",
            sessionScope: nil,
            accountIdentity: "alice@example.com",
            nativeSessionID: "sess-default-a",
            workingDirectory: cwd
        )
        let decision = SessionContinuityEvaluator.evaluate(
            threadID: "thread-1",
            scopedSessions: [ref],
            legacyProviderSessionIDs: [:],
            recordedACPClientID: nil,
            context: SessionExecutionContext(
                provider: .claudeCode,
                clientID: "claude-code",
                sessionScope: nil,
                accountIdentity: "bob@example.com",
                workingDirectory: cwd,
                requiresAuthentication: true,
                isSignedIn: true
            )
        )
        #expect(decision == .accountMismatch(expectedIdentity: "alice@example.com", currentIdentity: "bob@example.com"))
    }

    @Test func legacySessionUnderVerifiedDefaultResumesAndUnderNamedAccountBlocks() {
        let legacyMap = [AgentProvider.claudeCode.rawValue: "legacy-claude-1"]

        let underDefault = SessionContinuityEvaluator.evaluate(
            threadID: "thread-1",
            scopedSessions: [],
            legacyProviderSessionIDs: legacyMap,
            recordedACPClientID: nil,
            context: SessionExecutionContext(
                provider: .claudeCode,
                clientID: "claude-code",
                sessionScope: nil,
                accountIdentity: "alice@example.com",
                workingDirectory: cwd,
                requiresAuthentication: true,
                isSignedIn: true
            )
        )
        #expect(underDefault == .resume(nativeSessionID: "legacy-claude-1"))

        let underNamed = SessionContinuityEvaluator.evaluate(
            threadID: "thread-1",
            scopedSessions: [],
            legacyProviderSessionIDs: legacyMap,
            recordedACPClientID: nil,
            context: SessionExecutionContext(
                provider: .claudeCode,
                clientID: "claude-code",
                sessionScope: "/accounts/work",
                accountIdentity: "alice@example.com",
                workingDirectory: cwd,
                requiresAuthentication: true,
                isSignedIn: true
            )
        )
        #expect(underNamed == .accountMismatch(expectedIdentity: "Default", currentIdentity: "alice@example.com"))

        let unverifiedDefault = SessionContinuityEvaluator.evaluate(
            threadID: "thread-1",
            scopedSessions: [],
            legacyProviderSessionIDs: legacyMap,
            recordedACPClientID: nil,
            context: SessionExecutionContext(
                provider: .claudeCode,
                clientID: "claude-code",
                sessionScope: nil,
                accountIdentity: nil,
                workingDirectory: cwd,
                requiresAuthentication: true,
                isSignedIn: true
            )
        )
        #expect(unverifiedDefault == .unverifiedLegacyOwnership)
    }

    @Test func signedOutRequestsSignInAndMissingACPClientNeverFallsBack() {
        let signedOut = SessionContinuityEvaluator.evaluate(
            threadID: "thread-1",
            scopedSessions: [],
            legacyProviderSessionIDs: [AgentProvider.claudeCode.rawValue: "legacy-1"],
            recordedACPClientID: nil,
            context: SessionExecutionContext(
                provider: .claudeCode,
                clientID: "claude-code",
                sessionScope: nil,
                accountIdentity: nil,
                workingDirectory: cwd,
                requiresAuthentication: true,
                isSignedIn: false
            )
        )
        #expect(signedOut == .requiresSignIn)

        let missingACP = SessionContinuityEvaluator.evaluate(
            threadID: "thread-2",
            scopedSessions: [],
            legacyProviderSessionIDs: [AgentProvider.acp.rawValue: "acp-sess-1"],
            recordedACPClientID: "opencode",
            context: SessionExecutionContext(
                provider: .acp,
                clientID: "gemini",
                sessionScope: nil,
                accountIdentity: nil,
                workingDirectory: cwd,
                requiresAuthentication: false,
                isSignedIn: false,
                isClientAvailable: true
            )
        )
        #expect(missingACP == .missingACPClient(clientID: "opencode"))

        let authFreeACP = SessionContinuityEvaluator.evaluate(
            threadID: "thread-2",
            scopedSessions: [],
            legacyProviderSessionIDs: [AgentProvider.acp.rawValue: "acp-sess-1"],
            recordedACPClientID: "opencode",
            context: SessionExecutionContext(
                provider: .acp,
                clientID: "opencode",
                sessionScope: nil,
                accountIdentity: nil,
                workingDirectory: cwd,
                requiresAuthentication: false,
                isSignedIn: false,
                isClientAvailable: true
            )
        )
        #expect(authFreeACP == .resume(nativeSessionID: "acp-sess-1"))
    }
}
