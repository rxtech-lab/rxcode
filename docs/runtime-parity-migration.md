# RxCode desktop and Linux runtime migration plan

**Status** — Implementation in progress on `feat/linux-runtime` at `86d3e06e` plus local changes on 2026-12-28. The [handoff log](#handoff-log) records verified behavior and outstanding checks. The checklist tracks full acceptance, including physical devices, native builds and account-backed tests.

**Goal** — macOS and Linux execute the same Swift code for agent behavior. iPhone and iPad use the same chat views whether they connect through a Mac or directly to Linux. A user can start work on one device, continue on another, and open or save the resulting files.

## Start here

1. Read [AGENTS.md](../AGENTS.md), the [SDK migration notes](architecture/rxagentsdk-migration.md) and the [runtime guide](../Runtime/README.md). Inspect `git status --short` and preserve existing changes.
2. Start with the outstanding **M1** handoff check using a physical phone. The synthetic identity and legacy journal fixtures are in [ConversationTests](../Runtime/Tests/RuntimeTests/ConversationTests.swift) and [RuntimeSidebarTests](../RxCodeTests/RuntimeSidebarTests.swift). Keep provider replacement separate.
3. **M2** and **M3** can proceed in parallel after the identity contract is agreed. **M4** can start immediately with current small-file reads. Begin **M5** with portable resources and **M6** with the account authorization contract. Neither needs to delay chat UI reuse.
4. Update the [handoff log](#handoff-log) after each change. Check off a milestone only after its acceptance checks pass. Record partial work, skipped tests and the next specific action.

| Milestone | Deliverable | Dependency |
| --- | --- | --- |
| M1 | Stable conversation history and desktop visibility | Existing run journal |
| M2 | Shared project and personal chat screens on mobile | M1 identity and data source |
| M3 | One provider execution engine, shared turn state and rich events | Portable SDK build, M1 identity |
| M4 | File previews, image viewing and downloads on Mac, iPhone and iPad | Existing reads first, new transfer capability for large files |
| M5 | Share installed desktop MCP servers and complete skills with Linux | Existing configuration commands first, bundle and authorization support later |
| M6 | Authorize a paired runtime from a signed-in Flowcy account | Flowcy and RxAuth service agreement |
| M7 | Complete agent and workspace behavior, retire duplicate code | Verified replacements from M1–M6 |

## Starting point before migration

| Path | Behavior at initial review and source |
| --- | --- |
| Mac runs a local provider | [SDKBackendFactory](../RxCode/Services/AgentSDK/Backend/SDKBackendFactory.swift) constructs RxAgentSDK clients. [AgentEventBridge](../RxCode/Services/AgentSDK/Bridge/AgentEventBridge.swift) translates structured events. |
| Mac runs a Linux model | [RemoteRuntimeBackend](../RxCode/Services/RemoteRuntimeBackend.swift) uses [RemoteAgentTurn](../Packages/Sources/RxCodeChatKit/Runtime/RemoteAgentTurn.swift). It sends text, maps approvals and synthesizes empty tool inputs and results. [Preflight](../RxCode/App/AppState+StreamPreflight.swift) blocks Plan mode, Mac worktrees and local file attachments. |
| Linux executes a turn | [AgentProcess](../Runtime/Sources/RuntimeHost/AgentProcess.swift) implements separate Codex, Claude and ACP parsing. [Runs](../Runtime/Sources/RuntimeHost/Runs.swift) persists each run, handles one pending approval and starts a process with optional isolation. The [wire protocol](../Runtime/Sources/RuntimeProtocol/Protocol.swift) carries text, tool labels, status, decisions and changes. |
| Phone connects through a Mac | [RootView](../RxCodeMobile/Views/RootView.swift) uses [MobileChatView](../RxCodeMobile/Views/MobileChatView.swift) even when the Mac selects a Linux model. Mac sync supplies subscriptions, history and controls. |
| Phone connects directly to Linux | [MobileRuntimeWorkspace](../RxCodeMobile/Views/MobileRuntimeWorkspace.swift) reuses project and thread lists. [PairedRuntimeSession](../Packages/Sources/RxCodeChatKit/Runtime/PairedRuntimeSession.swift) opens [RuntimeChat](../Packages/Sources/RxCodeChatKit/Runtime/RuntimeChat.swift), which owns its own polling, header, transcript and text field. Personal chats already share some mobile components. |

## Agent tab comparison

| Behavior | Mac agent | Direct Linux agent before this change | Direct Linux agent now |
| --- | --- | --- | --- |
| Message receipts | Delivered until the provider accepts the message, then Read with the time | No delivery or read state on the user bubble | Uses the same receipt layout. The runtime records the first acknowledgement. Older hosts can show Read from provider activity without a timestamp. |
| Reopening a chat on mobile | Shows saved messages while refreshing | Fetched the conversation on every open, even when the contact was cached | Shows the last saved personal chat immediately, including offline. Checks the host for changes before enabling actions. |
| Typing | Based on read state and reply activity | Could appear while the runtime was starting | Uses the same typing rule as Mac conversations. |
| Reactions | Supports replies and tapbacks | Replies only | Supports replies and tapbacks through the shared message format. |
| Sending while busy | Can queue or steer a turn | Blocked until completion | Hosts advertising `agentFollowUps` queue messages in order and resume the preceding session. Live steering remains Mac-only. |
| Sending while offline | The mobile outbox holds messages until the Mac confirms delivery | Required a connection | Cached chats remain readable. Sending requires the runtime to confirm access and the current conversation. |
| Mobile attachments and project mentions | The composer supports attachments and linked project references | Text only | Still text only. The direct runtime has no equivalent attachment or project-reference payload for personal chats. |

The [history cache](../Packages/Sources/RxCodeChatKit/Runtime/RuntimeAgentHistoryCache.swift) separates machines and agents and validates the provider and model. It omits session credentials, account IDs, tool details and approval requests. Forgetting a machine, losing access or removing the profile clears its saved history.

## Migration checklist

### M1 — Make the same conversation visible everywhere

- [ ] **Show a mobile-started chat in the regular desktop sidebar and continue it on either device.**

With both devices paired to the same Linux host and granted conversation access, the Mac can already reopen runs under **Settings → Devices & Runtime → machine → Conversations**. See [RuntimeMachineView](../Packages/Sources/RxCodeChatKit/Runtime/RuntimeMachineView.swift) and [MachineConversations](../Packages/Sources/RxCodeChatKit/Runtime/RuntimeMachinePages.swift). The working tree also projects accessible threads into the [desktop sidebar](../RxCode/Views/Sidebar/RuntimeSidebar.swift), grouped by linked project or machine.

1. Add an optional stable conversation ID to submissions and persisted runs. The host assigns or validates it and returns it in summaries. Keep run ID, retry submission ID, task-board ID, provider session ID and account identity separate. Older Mac clients stored a conversation UUID in `taskID`, while [mobile tasks](../RxCodeMobile/State/MobileAppState+RuntimeTasks.swift) use that field for a board card. Preserve both legacy uses.
2. For old runs, follow validated parent links to the root run and use its ID as a stable fallback. Preserve aliases for old run-based links and Mac conversation mappings. Never merge unrelated roots using a title, path, task ID or provider session alone. Handle missing parents and cycles without losing accessible history. Keep original journals readable.
3. Keep Linux authoritative for remote history. Index by runtime identity and conversation ID, retaining workspace, agent, provider, account and delegation scope. Map explicitly linked projects into the Mac sidebar. Show remote-only projects under their machine without requiring a local clone. Include personal agents in their existing history. Deduplicate a Mac-originated thread when the same host reports it.
4. Add paginated summaries and history, stable titles, per-device read state and incremental updates with a resume cursor. Use existing `.runs` and `.fetch` for older hosts, paging parent history on demand beyond the current 50-parent limit. Opening a chat observes active work. Sending into an active turn must follow the shared queue or steering policy, never silently interrupt another device's work.
5. Have the host validate the expected latest turn, deduplicate retries and settle approvals once. On a stale response, reload the current state and retain the draft. Apply permissions on the host and clear inaccessible cached data on revocation.

**First regression tests** — Extend [RuntimeTests](../Runtime/Tests/RuntimeTests/RuntimeTests.swift) beside `personalAgentAndHandoff` to exercise two paired identities. Extend [MobileRuntimeWorkspaceTests](../RxCodeMobileTests/MobileRuntimeWorkspaceTests.swift) to assert that a follow-up changes the latest run ID while retaining one sidebar selection. In [RemoteAgentTests](../Packages/Tests/RxCodeChatKitTests/RemoteAgentTests.swift), distinguish explicit replacement of an abandoned turn from observing a live turn on another device. A retry with a host-assigned conversation ID must still resolve to the original accepted submission.

**Verify** — Start from a phone with the Mac offline. Reconnect the Mac, open one sidebar entry, observe streaming, answer one pending approval from either device, reply from the Mac and see it on the phone. Repeat in reverse, after restart, with over 50 turns, two simultaneous sends, a lost acknowledgement, an existing board task and identical IDs on two hosts.

### M2 — Reuse the complete mobile chat experience

- [ ] **Drive the existing project and personal chat layouts from either transport.**

Extract the Mac-specific subscriptions and actions from `MobileChatView` behind an observable data source. Provide Mac sync and direct-runtime adapters for history, events, capabilities, model selection, sends, queue, retry, interruption, approvals, file access and connection state. Scope drafts, scroll state, pending attachments, receipts and retries to the selected host and conversation. Never send Linux actions through the paired Mac outbox.

- Route project lists, New Thread, task cards, briefings, machine history and deep links through the same mobile destination. Keep the existing toolbar, Markdown renderer, transcript, composer, approval cards, banners and full-size empty states. Remove the extra machine headline. Place Files, Changes and Run As in the existing menus or dedicated sheets.
- Reuse [MobileAgentConversationView](../RxCodeMobile/Views/MobileAgentConversationView.swift) for the personal agent presentation. Preserve animated avatars, introductory state, quotes, voice, actions and public-message filtering. Use typed actions in place of runtime-injected UI controls. Keep tool details in project chat and agent activity history.
- Reuse the shared picker for all models available on the selected host, including Codex, Claude Code, OpenCode, Gemini CLI, Antigravity and other ACP clients. Include Flowcy and local models when available. Round-trip the full machine, client and model selection using [RemoteAgentSelection](../Packages/Sources/RxCodeChatKit/Runtime/RemoteAgents.swift). Gate controls using host support, provider support and device permissions.
- Keep a visible Close action during reconnect so users can return to Tasks. Use native sheets, confirmations, progress overlays and mobile haptics. Preserve the current appearance in media previews.

**Verify** — Compare actual iPhone and iPad screenshots for both connections using identical fixtures. Cover empty, loading, streaming, approval, interrupted, offline and resumed states. Check keyboard spacing, scroll position, a single header, action placement, and that switching hosts never delivers a draft to the wrong machine.

### M3 — Share provider execution and turn state

- [x] **Use the same SDK clients for Codex, Claude Code and ACP turns on macOS and Linux.**
- [ ] **Verify the full runtime on native x86_64 Linux, live provider sessions, and the remaining turn and workspace behavior.**

1. Both SwiftPM manifests and Xcode pin [RxAgentSDK v1.11.1](https://github.com/rxtech-lab/RxAgentSDK/releases/tag/v1.11.1).
2. [RuntimeHost](../Runtime/Sources/RuntimeHost/AgentProcess.swift) invokes the same clients through `RxAgentHeadless`, with host-managed launches, isolated environments, native session IDs and single-use approvals. [Runs](../Runtime/Sources/RuntimeHost/Runs.swift) journals normalized events. [RxCodeRuntimeCore](../Runtime/Sources/RxCodeRuntimeCore) holds conversation and tool event state.
3. Move shared session continuity, prompt assembly, model discovery, event reduction, queue and steering behavior, interruption, resume, permission modes, interactive questions and plan decisions into the shared implementation. Inject process launching, credential storage, persistence, workspace access and isolation. Keep Mac UI, IDE integrations and Linux service management outside the core. Preserve Linux job isolation and account boundaries.
4. Add negotiated structured events for tool IDs, inputs, results, errors, progress, todos, usage, context, attachments, file edits and supported reasoning indicators. Carry questions separately from approvals, including under Bypass. Keep legacy event kinds decodable. Show an unknown tool outcome when an older host only reports a name. Enable each feature only after the provider, host and client implement it.
5. Exercise provider behavior on both platforms with identical captured test fixtures. Keep active runs on their starting implementation. Never execute real user prompts twice for comparison.

**Verify** — Compare ordered events and final state for Codex, Claude Code and ACP, including named accounts, explicit model and effort, permission changes during streaming, questions, tool failure, cancellation, interrupted resume and recovery after restart. Test both native Linux architectures and macOS. Confirm an unavailable isolation engine cannot cause an unisolated launch.

### M4 — Preview and download files from the workspace and chat

- [ ] **Open source, Markdown, images and documents on Mac, iPhone and iPad.**
- [ ] **Download original files, including large and unsupported formats.**

[RuntimeFiles](../Packages/Sources/RxCodeChatKit/Runtime/RuntimeFiles.swift) now opens a [read-only preview](../Packages/Sources/RxCodeChatKit/Runtime/RuntimeFilePreview.swift) first. Legacy [workspace reads](../Runtime/Sources/RuntimeHost/Workspace.swift) return up to 2,000,000 bytes with a revision. Hosts with `fileRanges` support larger downloads and resumption while the preview stays open.

1. Introduce a shared file reference and loader. Resolve a workspace-relative path or host-issued artifact ID against the originating runtime, authorized workspace or agent, and revision. Use it for the file tree, Markdown links, attachments and tool outputs. Never interpret Linux paths as local Mac files or expose the agent's entire private directory.
2. Open a read-only preview first. Reuse [FilePreviewFormat](../Packages/Sources/RxCodeCore/Models/FilePreviewFormat.swift), the Markdown view, code viewer, [Mac native preview](../RxCode/Views/Sidebar/NativeFilePreviewView.swift) and [mobile transcript previews](../RxCodeMobile/Views/MobileChatTranscript.swift). Support zoomable images, PDFs and Quick Look where available. Keep media appearance adaptive. Offer a separate Edit sheet only for supported text with write access. Unknown formats retain file details and Download.
3. Provide Save As on macOS and Save to Files or Share on iOS. Preserve the original filename and bytes. Use an isolated preview cache per host and revision. Clear temporary copies on access loss and keep explicit user exports separate.
4. Add a negotiated file metadata and range-read API with bounded chunks, progress, cancellation, resume and final size and digest checks. Reauthorize reads, reject stale revisions and preserve current path, symlink and hard-link protections. Use the encrypted runtime connection for direct reads. For cloud-backed transfers, upload encrypted payloads directly to presigned S3 URLs and expire staged objects. Keep large bodies off serverless endpoints.

**Verify** — Open a Markdown file, line-linked source, PNG, PDF and arbitrary binary from Files and chat. Check output bytes for empty, exactly 2,000,000-byte and larger files. Cover reconnect, cancellation, a file changing mid-transfer, read-only access, denied paths, identical filenames on two machines and the older-host size limit.

### M5 — Share desktop MCP servers and skills

- [ ] **Select installed desktop resources and send them to a paired Linux runtime.**

The [runtime marketplace](../Packages/Sources/RxCodeChatKit/Runtime/RuntimeMarketplace.swift) uses shared catalogs. Installed settings remain separate. [Runtime management](../Runtime/Sources/RuntimeHost/Management.swift) accepts provider-wide instructions up to 64,000 UTF-8 bytes. [Share to Runtime](../RxCode/Views/Settings/RuntimeShareSheet.swift) also supports portable text bundles on capable hosts. Project-scoped MCP definitions are blocked because the destination applies to all projects and accounts for that provider.

1. Add **Share to Runtime** to desktop MCP and Skills settings. Read installed definitions from [MCPService](../RxCode/Services/MCPService.swift) and [MarketplaceService](../RxCode/Services/MarketplaceService.swift). Use a dedicated sheet to choose machine, provider, destination scope and items. Show changes, dependencies and conflicts before applying. Default to an explicit copy with Update and Remove actions. Preserve independent local and remote edits.
2. Reuse `.resources`, `.configure` and `.removeResource` for compatible instruction-only skills and portable MCP configurations. Check agent-management permission and transport support. Block scope expansion, or offer an explicit scope choice where supported. Test command availability inside the actual job environment. Flag Mac-specific binaries, local paths, localhost services and missing dependencies.
3. Add versioned skill bundles for `SKILL.md`, referenced scripts, templates and assets. Validate the manifest and paths, stage and verify contents, then activate atomically. Support repeat installation, change detection, conflict resolution and rollback. Do not silently omit required files on older hosts.
4. Transfer configuration and credential references only. Exclude secrets in arguments, URLs, headers, environment values and bundled files. Authenticate protected MCP services separately for the runtime, using browser consent on a paired device where needed. Keep credentials outside the run journal and return a per-item result. Do not expose the Mac's IDE listener to Linux.

**Verify** — Run a shared skill that reads a bundled template and invoke a shared MCP tool with the Mac offline. Test one stdio server, one HTTPS server, OAuth renewal, missing Linux dependencies, denied scope, stale updates, duplicate imports, removal and rollback. Check that no Mac secret appears in previews, transfer records or logs.

### M6 — Link a signed-in Flowcy account to Linux

- [ ] **Approve a runtime from an existing Mac or mobile Flowcy session and revoke it independently.**

[RxAuthService](../RxCode/Services/RxAuthService.swift) and [MobileCloudState](../RxCodeMobile/State/MobileCloudState.swift) own the current Apple account sessions. [Runtime provider login](../Runtime/Sources/RuntimeHost/ProviderLogin.swift) handles coding clients. Flowcy account linking needs its own authorization path. No general paired-runtime grant was identified in the reviewed local service code. Confirm the deployed contract before implementation.

1. Coordinate with the Flowcy backend (`github-pm`) and `rxlab-auth`. Check `app/api/v1/devices/route.ts`, `lib/auth/oidc-validator.ts` and the issuer's `app/api/oauth/token/route.ts`. Device registration assumes an existing sign-in. Existing Notes delegation and MCP authorization have narrower scopes. Define the allowed Flowcy operations and enforcement on each endpoint before enabling them.
2. Add **Connect Flowcy** in machine settings. Show the selected account, runtime identity and requested capabilities. After explicit approval, issue a single-use, short-lived authorization bound to that runtime. Have the runtime redeem it for its own renewable, revocable session. Never forward the Mac or phone's bearer token, refresh token, passkey or browser cookies.
3. Keep runtime credentials in protected host storage outside project folders, agent containers, exports and diagnostics. Authorize each operation against the Flowcy grant and paired-device permissions. Keep provider and MCP sign-ins separate. Show connected account, expiry or reconnect state, and an explicit **Disconnect Flowcy** action.
4. Support revocation from another signed-in device even if the runtime is offline. Define account-switch, sign-out and unpair behavior before rollout. Prevent a newly paired peer from inheriting account access. Invalidate affected caches and stop renewals on revocation. Leave other devices' sessions intact.

**Verify** — Use a test account. Authorize from Mac and mobile separately, then exercise an allowed operation with the approving device offline. Test denied operations, replay, expiry, wrong runtime, account changes, refresh after restart and remote revocation. Confirm the original device remains signed in.

### M7 — Finish behavior parity and retire duplicate paths

- [ ] **Move remaining shared behavior into the common core and remove superseded code.**

| Area | Required outcome |
| --- | --- |
| Personal agents | Share structured memory, context assembly, assignments, result delivery, schedules, hooks, avatar references and agent app lifecycle. Keep data and execution permissions scoped to each host. |
| Projects and tasks | Preserve task links, board revisions and run status across devices. Support host-local worktrees and attribute edits to a turn before labeling a workspace diff as thread changes. |
| Conversation management | Share rename, archive, pin, search, history, attachments and message actions. Preserve older threads, active approvals and pending sends. |
| Platform services | Advertise supported browser, screen, voice, preview, notification and local inference features. Keep hardware, native UI and service lifecycle in host adapters. |

**Verify** — Repeat the same project and personal agent workflows through Mac-local, Mac-to-Linux and direct mobile-to-Linux routes. Remove duplicated provider parsers, custom mobile project chat and redundant pollers only once replacement tests and migration checks pass. Keep necessary legacy wire decoders.

## Rollout and rollback

1. Extend [RuntimeCapability](../Runtime/Sources/RuntimeProtocol/RuntimeCapability.swift) with opt-in features. Missing flags must leave new features off. Enforce device permissions in [RuntimeHost](../Runtime/Sources/RuntimeHost/Runtime.swift) for every command. Test legacy clients against upgraded hosts and upgraded clients against legacy hosts. Avoid sending unknown enum cases to older decoders.
2. Ship tolerant readers before new writers. Introduce optional fields and rebuildable indexes. Test upgrading a copy of an old journal, reopening existing tasks, and rolling back without duplicating or losing turns. Retain the last compatible data format until rollback has been exercised.
3. Enable each change independently on a disposable paired runtime. On regression, disable the new path for subsequent turns, preserve active jobs, retain journals and recover from the last acknowledged cursor. Record the tested SDK, client and host revisions. Keep publishing and production deployment separate from local verification.

## Verification commands

Run relevant checks from the repository root. These are instructions for implementation work. A successful build alone does not verify multi-device behavior.

```bash
swift test --package-path Runtime
(cd Runtime/service && go test ./...)
swift test --package-path Packages --no-parallel \
  --filter 'RemoteAgentTests|RuntimePersonalChatTests|FilePreviewFormatTests|RuntimeFile|RuntimeHistory|RuntimeAgent|RuntimeName'

xcodebuild -project RxCode.xcodeproj -scheme RxCode -configuration Debug build
xcodebuild -project RxCode.xcodeproj -scheme RxCode -testPlan UnitTestPlan \
  -destination 'platform=macOS' -only-testing:RxCodeTests/RemoteRuntimeChatTests \
  -only-testing:RxCodeTests/AgentEventBridgeTests \
  -only-testing:RxCodeTests/DesktopCloudAgentVisualTests/testRuntimeFilePreview test

xcrun simctl list devices available
# Set SIMULATOR_ID to an available iPhone UDID, then repeat with an iPad UDID.
xcodebuild -project RxCode.xcodeproj -scheme RxCodeMobile -testPlan MobileUnitTestPlan \
  -destination "platform=iOS Simulator,id=${SIMULATOR_ID}" \
  -only-testing:RxCodeMobileTests/MobileRuntimeWorkspaceTests \
  -only-testing:RxCodeMobileTests/MobileRuntimeTaskTests \
  -only-testing:RxCodeMobileTests/MobileRuntimeBriefingTests \
  -only-testing:RxCodeMobileTests/RuntimeVisualTests test

make linux-runtime ARCH=arm64
# On an Apple Silicon Mac, set ARCHIVE to the trusted ARM64 archive just built.
bash Runtime/Integration/direct-handoff.sh "$ARCHIVE"
make linux-runtime ARCH=x86_64
```

The [local packaging script](../Runtime/ci/local.sh) prefers Apple container on macOS. Cross-builds can skip Swift process tests. Run those on native Linux for each architecture. Follow the [runtime integration notes](../Runtime/README.md) for provider fixtures, isolation and handoff tests. Inspect and share screenshots for affected platforms after UI changes.

## Handoff log

| Date | Verified work | Next action |
| --- | --- | --- |
| 2026-12-28 | Reviewed source paths and documented the plan. | M1 — Add a legacy journal fixture with a phone-created thread, a Mac-created thread and a task card. Prove the three identities stay distinct across a follow-up and restart. |
| 2026-12-28 | **M1** · Working tree on `86d3e06e`. Added conversation identity, legacy ancestry, paged history, per-device reads, stale-turn protection and Mac sidebar entries. Legacy, retry, task and permission tests passed. [Direct handoff](../Runtime/Integration/direct-handoff.sh) passed on ARM64 Linux with two macOS identities and scripted ACP, including approval, follow-up, restart and revocation. | Repeat with the actual Mac and phone apps starting offline in alternating order, including simultaneous sends and rollback to a legacy host. |
| 2026-12-28 | **M2** · Mobile project and personal chats reuse the existing views. Simulator fixtures covered Mac and direct routes, approvals, queueing, draft isolation and reconnect. See the local screenshot index in `output/runtime-parity/verification.md`. | Exercise keyboard, scrolling, switching hosts and reconnect through a real network change. Check the alternate entry points and provider controls on a paired device. |
| 2026-12-28 | **M3** · Added `RxCodeRuntimeCore` and negotiated tool details with legacy fallback. Provider fixtures and Mac event bridge tests passed. RxAgentSDK 1.9.2 still guards CLI clients for macOS and requires Swift 6.3. The Linux build uses 6.2. | Build a portable SDK product on both Linux architectures first. Then compare provider events, questions, usage, permission changes and resume behind a per-provider switch. Existing launchers remain active. |
| 2026-12-28 | **M4** · Added workspace-bound previews and export, range reads, revisions, digest checks and transfer recovery while the preview stays open. Host, loader and link tests passed. The live fixture read file ranges. Screenshots cover Markdown on all three platforms. | Check native exports and previews for PNG, PDF, source and unsupported formats on physical devices. Attachment and artifact support still needs end-to-end coverage. |
| 2026-12-28 | **M5** · Added Share to Runtime for portable configurations, revision checks, removal and versioned text skill bundles. Tests covered blocked inputs, conflicts, rollback and a script reading a template. | Verify stdio and HTTPS tool calls in an isolated job with the Mac offline. Protected MCP authentication, binary assets and job-specific dependency probes remain open. |
| 2026-12-28 | **M6** · Local Flowcy and RxAuth review produced a [grant proposal](runtime-flowcy-grant.md). No general runtime grant was found. No account session was transferred. | Confirm the first allowed operation, issuer, binding and revocation endpoints with the service owners before enabling linking. Test both approval routes on a disposable account. |
| 2026-12-28 | **M7** · Kept existing provider parsers and compatibility paths. Local evidence and test counts for this working tree are in `output/runtime-parity/verification.md`. No release or deployment. | Verify agent lifecycle, workspace and conversation management across all three routes. Retire paths individually when replacement and rollback checks pass. |
| 2026-12-28 | **M7 partial** · Machine and agent history use the shared conversation summaries directly. Removed a second grouping pass, per-row title lookup and separate assignment list. Fixed repeated acknowledgements splitting an assignment from its host conversation. All 21 focused history, agent selection and personal chat tests passed. | Keep legacy readers, provider parsers and polling that still serves active jobs until their replacements pass the handoff tests. |
| 2026-12-28 | **M3 and M6 prerequisites** · Rechecked the [SDK manifest](https://github.com/rxtech-lab/RxAgentSDK/blob/45e69fb/Package.swift) at v1.10.0 and the default branch. Both still export only the umbrella product with macOS-only CLI clients. The newer local Flowcy and RxAuth main refs still lack a paired-runtime grant. | Keep both SDK pins at 1.9.2. Verify the headless product on Linux and obtain the service contract before switching production paths. |
| 2026-12-28 | **M3 SDK candidate** · Prepared `output/runtime-parity/RxAgentSDK-v1.10.0-headless.patch` against isolated `45e69fb`. Added a UI-free Swift 6.2 product and fixed a Linux pipe EOF stall. Passed 123 tests on Linux ARM64 and 126 focused macOS tests. The client target built under x86_64 emulation. A separate Linux consumer constructed all three clients after clean patch application. | The patch is local. Exercise native x86_64, parent lifetime, restricted job environments, account boundaries and approval transport before enabling a provider. Keep both live SDK pins unchanged until there is a shareable revision. |
| 2026-12-29 | **M3 shared SDK** · Switched both hosts to the same Codex, Claude Code and ACP clients. A clean application of the temporary SDK patch matched local SDK commit `e63ecf9`. Passed 132 SDK and 83 runtime tests on Linux ARM64, 216 focused SDK and 84 runtime tests on macOS, the Go service tests, and the direct Mac-to-Linux handoff with scripted OpenCode. | The release pin supersedes this patch. Verify live providers with real job isolation. |
| 2026-12-29 | **M3 release** · [RxAgentSDK v1.11.0](https://github.com/rxtech-lab/RxAgentSDK/releases/tag/v1.11.0) replaces the temporary patch. The [SDK checks](https://github.com/rxtech-lab/RxAgentSDK/actions/runs/52570824445) passed on both Linux architectures, macOS, iOS and visionOS. With the release pin, 83 runtime tests passed on Linux ARM64 and 84 on macOS. The scripted OpenCode handoff passed across both hosts, including restart and access revocation. | Test the complete runtime on native x86_64 Linux and exercise live accounts in isolated jobs. |
| 2026-12-29 | **M2 and M3, Agent tab** · The working tree adds [receipts, cached personal history and follow-ups](#agent-tab-comparison). The host suite passed on macOS with 12 environment-dependent skips. All 57 focused package tests, 10 iPhone simulator tests and 2 Mac tests passed. Native captures are in `output/agent-tab-parity/`. Two separate photo layout tests failed again in isolation. | Verify timed receipts, queue order and offline reopening on a physical phone with an updated Linux host. Review photo sizing fixtures separately. |

**M2 visual review, 2026-12-28** — Compared empty, loading, project, streaming, approval, interrupted, reconnecting and resumed views on both mobile simulators. The original reconnect capsule covered the title. The shared layout now reserves space above navigation. Fresh iPhone and iPad runs each passed all eight workspace tests. The screenshots show separate Close and Retry actions and the same draft after reconnect. Review `iphone-offline.png` and `ipad-offline.png` under `output/runtime-parity/`. Check real keyboard spacing and tap behavior on hardware.

Both ARM64 and emulated x86_64 Linux packages passed the Go tests, executable self-check and service startup. The ARM64 build passed 81 Swift tests. The x86_64 cross-build used locally cached dependencies and skipped the Swift suite. Run it on native x86_64 Linux before release. The direct handoff used a disposable scripted provider with job isolation disabled in the test VM. It does not verify production provider login or container isolation.

For each subsequent entry, include the milestone, commit or working-tree changes, checks and results, screenshot or log locations, remaining risks and the next action. Never include credentials or private conversations in fixtures or evidence.
