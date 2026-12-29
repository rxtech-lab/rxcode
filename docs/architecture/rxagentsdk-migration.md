# RxAgentSDK Migration

RxCode delegates reusable agent lifecycle management, downloads, account handling,
process ownership, and conversation execution to
[RxAgentSDK](https://github.com/rxtech-lab/RxAgentSDK/releases/tag/v1.11.1), pinned to **1.11.1**
(`94b4254601362c90ee0d6f8f7417f068540ffaa3`) in both Swift packages, the app, and the MessageList simulator.
The Linux host links `RxAgentHeadless` and supplies the account environment,
working directory, isolation policy, and approval decisions for each job.

## Ownership Boundaries

| RxAgentSDK (`v1.11.1`) owns | RxCode owns |
| --- | --- |
| `RxAgentManagement` & `AgentManagementUI` (profiles, avatars, Live2D, `AgentClientManager`, `AgentClientSettingsView`, install/account/editor sheets) | Projects, worktrees, conversation persistence, and search |
| Native & ACP discovery, version catalog, staged downloads/updates, and interrupted-install recovery (`AgentRuntimeInstaller`, `AgentVersionCatalog`, `NativeAgentRuntime`, `ACPClientRegistry`, `ACPClientStore`, `AntigravityRuntime`) | `DownloadCenter` presentation and `LegacyAgentConfigImporter` (strict non-secret ACP config migration) |
| Multi-account isolation (`sessionScope`, Keychain-backed ACP credentials, native account directories, non-secret `accountIdentity`) | `ChatThread.scopedSessions` and `SessionContinuityEvaluator` (preventing cross-account or unverified legacy continuation) |
| Agent execution (`ClaudeCodeClient`, `CodexClient` with `CodexMCPVerificationPolicy`, `ACPClient`/`ACPRuntime` with startup cancellation, scope invalidation, and `session/resume` or `session/load`) | `SDKAgentBackend`, `SDKBackendFactory`, `AgentEventBridge`, `SDKPermissionResolver`, and RxCode UI approval presentation |
| Parent-death process ownership (`ProcessLifetimeWatcher` integrated into `ManagedProcess`) | `InspectorProcessMonitor`, app lifecycle recovery, planning/review workflows, mobile sync, and IDE MCP tools |
| Local model harness (`RxAgentHarness`), `AgentMarkdownUI`, and `AgentMessageListUI` | Local MLX/GGUF/media weight storage and `RxCodeChatKit` workspace surfaces |

## Architecture & Shared State

1. **Single `AgentClientManager` instance** owned by `AppState` (`AppState+AgentClientManager.swift`):
   - Runs `LegacyAgentConfigImporter` on launch to import non-secret ACP configurations without touching legacy credential stores, logging secrets, or replaying `authMethodId`.
   - Feeds Settings (`AgentSettingsTab` embedding `AgentClientSettingsView`), Onboarding (`OnboardingView`), the chat composer (`ChatModelControls` readiness & account sheets), and `SDKBackendFactory`.
   - Account switches bump `accountGenerationByClient` (discarding stale delayed discovery results), invalidate pooled connections, and refresh account-dependent models and rate limits without restarting RxCode.
2. **Execution seam (`SDKAgentBackend` + `SDKBackendFactory`)**:
   - Claude Code, ACP/Antigravity, and Codex default to `RxAgentSDK 1.11.1` execution.
   - Each provider can be rolled back independently for subsequent requests without affecting in-flight turns:
     - `UseAgentSDK.claudeCode` (`Bool`)
     - `UseAgentSDK.acp` (`Bool`)
     - `UseAgentSDK.codex` (`Bool`)
     - Global override: `UseAgentSDK` (`Bool`), or environment `RXCODE_AGENT_SDK_PROVIDER` (`claudeCode`, `acp`, `codex`, `all`, `none`).
   - `SDKBackendFactory` enforces strict ACP client lookup (never falling back to an unrelated enabled ACP client) and configures `CodexClient` with `CodexMCPVerificationPolicy` so Codex validates `config/read` and paginated `mcpServerStatus/list` before submitting `turn/start`.
3. **Session continuity (`ChatThread.scopedSessions` + `SessionContinuityEvaluator`)**:
   - Records `(provider, clientID, sessionScope, accountIdentity, nativeSessionID, workingDirectory)` while preserving decoding of legacy `providerSessionIdsJSON`.
   - Prevents automatic loading of another account's session, a replaced login in the same Default folder, or a legacy Default session under a named account.

## Remaining Compatibility Adapters

- Legacy services (`ClaudeService`, `CodexAppServer`, `ACPService`, `ACPInstallerService`, `ACPRegistryService`) remain in place during the rollout validation period to support per-provider rollback, secondary background operations (usage/rate limits, summaries), and existing regression tests.
- Locally vendored `RxAgentManagement`, `AgentManagementUI`, `RxAgentManagementTests`, `AgentRuntimeInstaller.swift`, `AgentVersionCatalog.swift`, `AgentRuntimeSettingsView.swift`, `AgentRuntimeInstallSheet.swift`, `AntigravitySettingsRow.swift`, and `AntigravitySetupSheet.swift` have been removed.
