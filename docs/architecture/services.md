---
slug: architecture/services
title: Runtime Services
description: Catalog of RxCode's agent runtime and supporting services.
---

# Runtime Services

RxCode isolates integrations behind actor-based and service-oriented types under
`RxCode/Services/`. They fall into two groups: agent runtime services that run
and stream from coding agents, and supporting services that back persistence,
search, sync, Git, updates, and platform integrations.

## Agent runtime services

| Service | Role |
| --- | --- |
| `ClaudeService` | Runs Claude Code: process discovery, streaming, summaries, CLI session integration. |
| `CodexAppServer` | Runs Codex app-server sessions; parses protocol events; fetches Codex models and rate limits. |
| `ACPService` | Runs ACP clients (e.g. OpenCode, Gemini CLI); manages pooled sessions, protocol I/O, model discovery, permission bridging. |
| `ACPRegistryService` / `ACPInstallerService` | Fetches ACP registry data and installs compatible ACP client binaries. |
| `PermissionServer` | Local HTTP server for CLI permission hooks and approval handoff to the UI. |
| `MCPService` | Reads, writes, probes, and adapts MCP server configuration for supported agent runtimes. |
| `IDEServer` tools | Exposes project / thread / search / memory tools to agents via the in-app IDE MCP server. |

## Supporting services

| Service | Role |
| --- | --- |
| `PersistenceService` / `ThreadStore` | JSON-backed persistence under Application Support; thread/session storage. |
| `ThreadSearchService` | On-device embedding and natural-language search over chat threads. |
| `MobileSyncService` | E2E-encrypted mobile pairing, relay communication, APNs fan-out, live sync events. |
| `RunService` / `RunProfileDetector` | Run profile execution and detection for Xcode, npm, make, and shell workflows. |
| `GitHubService` | OAuth device flow, Keychain token storage, SSH key management, repo browsing, cloning. |
| `MarketplaceService` | Skill / plugin catalog fetching and installation. |
| `RateLimitService` | Claude usage API polling, OAuth token refresh, usage tracking. |
| `UpdateService` | Sparkle-based update manager. |
| `BashSafety` | Read-only command validation for agent-exposed shell helpers. |

## Diagnosing paired sync delays

On the Mac, start this stream before reproducing the delay. For iOS, select
the phone in Console and filter by the `SyncTraffic` category. Both Debug
and Release emit notice-level summaries for each active 10-second window.

```sh
log stream --style compact --predicate 'subsystem == "app.rxlab.flowcy.code" AND category == "SyncTraffic"'
```

- Compare `count` and `est_json_bytes` by payload type and path. Each desktop
  send counts once per recipient. Snapshots reuse their JSON size budget.
  Other send sizes are extrapolated from `samples` off-main encodes. Missing
  sizes mean no sample was available. Encryption and framing add more bytes.
- Compare `avg_ms` and `max_ms` across stages. Snapshot preparation includes
  the preceding agent hub send. The `send` stage ends at local transport
  completion. The `handle` stage measures synchronous inbound processing.
  On iOS, `waitForHistory` measures from subscribing until the matching
  thread snapshot is applied, the send fails or the request times out.
- Look for frequent background message updates, `duplicateMessage`,
  `missingMessage`, `unchangedHub`, or workspace snapshots with
  `noTrackedChanges` or `metricsOnly`. These are candidates for investigation.
  An unchanged message can still carry a useful session status change.

With compact sync, opening a chat requests just that thread's history.
Workspace snapshots carry summaries for the included threads. Opening the
briefing timeline requests full history once, then changes when the Mac still
has the previous revision. Older clients continue receiving full snapshots.

To compare device runs, start before launching the phone app and include
the end of the connections in each capture. Use the same actions and duration.

```sh
/usr/bin/log show --archive phone.logarchive --style ndjson --info --debug \
  --predicate 'process == "RxCodeMobile"' | python3 scripts/sync_traffic_report.py
```

The report adds incoming and outgoing connection counters once per process
and connection ID. These are lifetime totals for completed Bonjour TCP and
WebSocket connections. Open sockets and missing network summaries can cause
undercounts. Other WebSockets in the app can increase the total. Use the
`SyncTraffic` events to attribute changes to specific operations.

## Implementation guidelines

- Prefer existing services, models, theme tokens, and helpers over new abstractions.
- Avoid blocking the main actor with process, file, network, or parsing work.
- When adding agent features, account for Claude Code, Codex, and ACP behavior
  unless the feature is explicitly provider-specific.
- When changing sync payloads, preserve backward/forward compatibility — mobile
  and desktop versions can differ.
- When changing persistence formats, add migration or tolerant decoding rather
  than assuming fresh data.

See [Data Flow](data-flow) for how these services participate in a request and
[Swift Packages](packages) for the package boundaries they respect.
