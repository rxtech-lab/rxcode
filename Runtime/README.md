# RxCode Linux runtime

Development build. Use a disposable Linux account and test repositories. The Swift host owns the identity, device permissions, workspaces, agent sessions, approvals and run journal. The Go adapter runs the local admin socket, HTTP and WebSocket transports, user installation and maintenance commands. Apple clients use `RuntimeProtocol` for transport and `RxCodeRuntimeCore` for conversation history. The existing Mac-to-mobile sync path stays separate.

## Install the preview

Use a Linux account with Git and a compatible RxCode development client. Download the archive for your CPU from [runtime-v0.1.8](https://github.com/rxtech-lab/rxcode/releases/tag/runtime-v0.1.8) along with `SHA256SUMS`. Choose `arm64` for aarch64 or `x86_64` for amd64. In a new directory containing only the checksum file and your archive, run

```bash
sha256sum --ignore-missing -c SHA256SUMS &&
  tar -xzf rxcode-runtime-0.1.8-linux-*.tar.gz &&
  ./rxcode install
export PATH="$HOME/.local/bin:$PATH"
rxcode start
rxcode pair
```

If your account has no systemd user session, run `rxcode serve` in one terminal and `rxcode pair` in another. The macOS SSH installer defaults to the signed `0.1.8` preview.

## Deploy a local test build from macOS

Open **Devices & Runtime → [machine] → Deploy Local Build…** and sign in over SSH as the Linux user who runs the paired service. The sheet shows the processor and the build command. From the RxCode repository root, run the command for that server.

```bash
make linux-runtime                # Same processor as the build machine
make linux-runtime ARCH=arm64     # ARM64 Linux
make linux-runtime ARCH=x86_64    # Intel or AMD Linux
```

On macOS the target uses Apple `container` when available, with Docker as a fallback. Use `ENGINE=docker` to select Docker explicitly. A native Linux host with Swift and Go can build directly. Native builds run the Swift tests. All builds run the Go tests, check the executable and start the service in a temporary home before writing `Runtime/dist/rxcode-runtime-0.0.0-local.<timestamp>-linux-<arch>.tar.gz`.

Click **Choose File…** and select the archive. Review the destination and version, then choose **Deploy… → Deploy and Restart**. Local builds are unsigned and run as your SSH user. Only select a build you trust. RxCode checks the processor, upload checksum and paired identity, refuses to interrupt busy work, and restores the previous version if the new service fails its startup checks.

Rebuild to get a fresh version for each change. If a version already exists on Linux, its files must match. To switch back to the signed preview, open **Repair… → Update Runtime**.

## Build and run

The Linux host uses the same RxAgentSDK Codex, Claude Code and ACP clients as
the Mac. OpenCode uses the ACP client. The runtime supplies per-job accounts,
workspaces, container mounts, approval decisions and history. The SDK handles
process I/O, provider messages and session resume.

SwiftPM resolves [RxAgentSDK v1.11.2](https://github.com/rxtech-lab/RxAgentSDK/releases/tag/v1.11.2)
for both hosts. The Linux runtime links the `RxAgentHeadless` product and
requires glibc 2.34 or later. The Swift 6.2 Ubuntu 22.04 image meets this requirement.

Use Swift 6.2, Go 1.23 or later, Git and a Linux x86_64 or ARM64 host. Build from the repository root. The archive contains the executable, its sibling adapter and a VERSION file. Keep these together.

```bash
bash Runtime/ci/package.sh 0.1.8
mkdir -p "$HOME/rxcode-test"
tar -xzf Runtime/dist/rxcode-runtime-0.1.8-linux-*.tar.gz -C "$HOME/rxcode-test"
"$HOME/rxcode-test/rxcode" install
export PATH="$HOME/.local/bin:$PATH"
rxcode start
rxcode status
rxcode doctor
rxcode pair
```

The example assumes a single archive in the output directory. On systems without a systemd user session, run `rxcode serve` under a foreground supervisor instead of `start`. Installation turns on lingering for your account, so the service keeps running after you sign out and starts at boot. If your system reserves this for administrators, `rxcode install` prints the command to run. It never uses sudo. The app's SSH setup tries passwordless sudo for this one command. Archives up to 0.1.2 don't enable lingering when installed from a terminal.

The service reads optional environment variables from `~/.config/rxcode/environment`. Restart it after changes. The default relay is `wss://relaycode.rxlab.app/ws`. Set `RXCODE_RELAY=` to disable it. Direct transport for general runtime commands is opt-in. For example, `RXCODE_DIRECT=http://192.168.1.8:38151/runtime` advertises that URL and listens on all interfaces. Use a firewall. A localhost or 127.0.0.1 address binds only to IPv4 loopback. The direct listener speaks HTTP with encrypted message bodies. The relay sees routing metadata. Both endpoints need reasonably synchronized clocks.

### Large file downloads

For workspace files over the 25 MiB S3 attachment limit, Mac, iPhone and iPad try to read encrypted ranges directly from the runtime. If the direct connection fails, the client retries the missing range through the encrypted relay and stays on the relay for that revision until you reload. A permission denial or changed revision stops the transfer. Workspace downloads do not need an S3 upload or a Flowcy token.

An explicitly paired direct address takes precedence. Otherwise the runtime can offer a public IP in the encrypted file metadata. With the relay enabled and no `RXCODE_DIRECT`, reading a large file's metadata opens a temporary listener on TCP port 38151 on a public interface. It accepts only encrypted range requests from paired devices and closes after two minutes of inactivity. RxCode does not change firewall rules. A blocked port or missing public address leaves the relay available.

Set `RXCODE_DOWNLOAD_IP=` to disable the temporary listener. For a server behind NAT, set `RXCODE_DOWNLOAD_IP` to its public IP and forward TCP port 38151 to the server. With this override the temporary listener binds all interfaces. A configured `RXCODE_DIRECT` reuses its existing listener.

## Repair or update over SSH

On macOS, open the machine and choose **Repair…** in the Connection section. The same action appears when the runtime can't be reached or a request fails. Sign in over SSH, then choose one of these.

- **Update Runtime** installs the signed preview, restarts the service and checks its identity. It waits for running agents and restores the previous version if the new one doesn't start. Previews before a stable signing key exists can only be updated this way.
- **Keep Running After Logout** appears when lingering is off. Without it, systemd stops the runtime about 10 seconds after your last logout.
- **Install Developer Tools** appears when Node.js 18 or later with npm, Python with venv, Go, Bun or Docker is missing. See [Developer tools](#developer-tools).
- **Fix with Agent** starts a coding agent on the Mac. It works through the signed-in SSH connection as your Linux user and never receives your password or key. The chat opens in a dedicated window. Closing that window ends its access.

### Developer tools

SSH setup on macOS ends by checking the server for Node.js, Python, Go, Bun and Docker. If any are missing, choose the ones you want and a model. A coding agent on the Mac installs them over the signed-in SSH connection and opens a dedicated chat window. Choose **Show Progress** for the checklist and latest status. Closing the window ends SSH access.

The agent uses sudo only when it doesn't need a password. Otherwise it installs what it can in your home folder and gives you the commands for the rest. It asks before adding your user to the `docker` group, which grants full control of the server. When it stops, RxCode runs each tool on the server with the service's PATH, so a tool only counts as installed if the runtime can use it.

`rxcode doctor` checks Node.js, npm, Docker and the network path to the relay. `rxcode logs` records why the relay connection failed.

## Job isolation

Each job runs in its own Docker container. This is on by default. To change it, open the machine in the app and choose **Job Isolation**. That needs the `maintenance` permission. The setting applies to new jobs. Runtime 0.1.4 and earlier always run agents directly on the server.

If Docker is missing, stopped or closed to the Linux user, new jobs fail and say why. They never fall back to running without a container. The Linux user needs access to Docker, through rootless Docker or the `docker` group. That group gives the user, but not the containers, full control of the server.

A container has

- the project's folder, or the agent's own folder, at the same path as on the server
- the selected client, read-only, and the folder where it keeps its sign-in, settings and sessions
- a home folder kept in `~/.local/share/rxcode/sandboxes` for each project, so package caches last. Named accounts use the account's folder instead
- the Git name and email of the Linux user, and the sign-in that RxCode saved for this project
- the service's environment variables, including those from `~/.config/rxcode/environment`
- outgoing network access

It runs as the Linux user without extra privileges, and is removed when the job ends. Project jobs see only their own working copy. Personal chats receive registered project names and read-only mounts of the projects named in the user’s message. Follow-ups keep the most recent selection in that conversation. Use a project thread to edit files. Personal chats receive no project Git sign-ins. The rest of the home folder, the runtime's identity and Docker itself stay outside the container. Some things work differently from a job that runs directly on the server.

- **Tools** come from the image, not from the server. The default, `node:22-bookworm`, has Node.js, Python, Git and C build tools. The first job downloads it. For Go, Bun or other tools, choose your own image. It needs Git and Node.js, and can't be based on Alpine Linux.
- **Git** can't use the Linux user's own SSH keys or stored passwords. See [Private repositories](#private-repositories).
- **Stdio MCP servers** run in the same container. System commands such as `npx` come from the image. Other programs are shared read-only. Only manually configured servers mount absolute paths from their arguments.
- **Local services** on the server's `localhost` are out of reach, and `rxcode share` can't open a port inside a container.
- **Codex** uses the container for isolation. In linked projects, Auto pairs `on-request` with Codex's `auto_review` reviewer on new and resumed turns. Ask and personal chats keep the stricter `untrusted` command policy in containers.
- **Other ACP clients** keep their sign-in in folders that the runtime recognizes by name. If a client seems signed out, add a named account and sign in there.

An agent can change the settings of its own client. The runtime starts clients outside a container only to sign in, so review those settings before you sign in again or use the same client yourself on the server. Projects share these folders if they use the same client and account.

## Devices and work

On macOS, open **Devices & Runtime → Add Runtime** and enter the link from `rxcode pair`. On iPhone or iPad, scan the code with Camera or open **Remote Workspace → Pair Runtime** in RxCode. The same menu lists paired Macs and remote servers. Treat the entire invitation as a secret. The fragment expires in five minutes. Compare the six digits on both devices before entering `y`. Pair each client independently.

A paired Mac with the `devices` permission can invite a phone or tablet without the terminal. Open the machine, choose **Show QR Code…** under Manage and scan the code with Camera on the other device. Choose **Pair Device** only if both show the same six digits. The new device gets the same permissions as one approved in the terminal and connects directly to the runtime. The invitation uses the addresses that the Mac has for the runtime. Closing the sheet cancels it. Runtime 0.1.6 and earlier need an update first.

On macOS, choose **Set up over SSH** and enter your Linux server address and username, or select a saved SSH host. Leave the port under **Advanced settings** blank to use your SSH configuration. Choose **Password** for a server password, **Private key file** for a PEM or OpenSSH private key, or **SSH settings** to use your existing configuration in the embedded terminal. Compare any new fingerprint with the server owner’s copy before accepting it. RxCode uses system OpenSSH and does not save your password, key passphrase or selected key file.

An existing installation with a working systemd user session can be paired without a download. The SSH account grants the initiating Mac all permissions. A fresh installation requires a signed preview version and a pinned key. The independent SSH setup check currently uses the hosted relay. Direct addresses can be provided through terminal pairing.

- Use `rxcode devices`, `rxcode grant KEY status,projects,modify,execute,approve,previews` and `rxcode unpair KEY` on Linux. Grant replaces the entire permission set. Additional permissions are `agents`, `devices` and `maintenance`. A paired administrator can edit another device's permissions in machine details.
- With the `agents` permission, open **Settings → Agent** and choose the Linux machine in the toolbar, or open **Coding Agents** on the machine. **Install Client** offers Codex and Claude Code through npm. OpenCode and other compatible clients come from the ACP registry. Existing npm installations of OpenCode remain available with their original accounts. The packaged service downloads registry clients over HTTPS. Extraction or installation requires tar, unzip, npm or uv depending on the release. The server checks the requested release against the official registry before installing it. Only install trusted clients.
- During installation and updates, the progress panel shows the current stage. For registry binaries it shows downloaded bytes, transfer speed and a percentage when the server supplies the file size. npm and uv report package activity when available. Older runtimes show elapsed time while RxCode waits for the result.
- Choose the trash button on a client to uninstall it from the selected machine. The runtime can remove registry installations and matching npm packages under `~/.local`. Finish active jobs and sign-ins first. Accounts, settings and conversations remain on the server. Older runtimes and externally managed clients have no trash button.
- Choose **Sign In** or **Manage → Sign In** on your paired Mac or iPhone. Open the provider link from the sign-in sheet and approve access in the browser. Keep the sheet open until the provider confirms sign-in. RxCode forwards a matching OAuth state and localhost callback through the encrypted connection. You do not need an SSH tunnel. Sessions expire after ten minutes.
- Codex defaults to browser sign-in. Choose **Use Device Code Instead** if the local port is busy. Claude Code, OpenCode and other ACP clients retain their terminal prompts for provider selection and manual codes. ACP clients can also advertise agent or environment-variable methods. Automatic callback forwarding requires a state parameter and an HTTP loopback redirect.
- The runtime also detects Gemini CLI (`gemini --acp`) and Antigravity CLI (`agy acp`) on its PATH. For Gemini, select **Log in with Google**. Antigravity runs `agy login` and offers **Enter a Code Instead** for manual authorization.
- Use the account menu to **Add Account**, then sign in to that profile. Selecting an account affects new conversations for that client across paired devices. Resuming a conversation keeps its original profile. Default uses the service user's environment. Named accounts use separate home and configuration directories. This separates settings within one Linux user. Only job isolation keeps an agent away from other accounts. An indicator shows completed setup, and cannot detect later token expiry. Provider files and ACP environment credentials remain on Linux. The latter are stored in owner-only plaintext files under the runtime data directory.
- The runtime asks Codex, Claude Code, OpenCode and other ACP clients which models they offer for the active account. It reports the results to devices with the `execute` permission. Codex uses the app server’s `model/list` and Claude Code uses its initialization response. Neither sends a prompt. For Antigravity the runtime tries `agy models` first to include effort variants, then falls back to ACP. Successful lists are cached on the runtime for one hour and shared across paired devices. Updating the client, signing in or changing accounts invalidates the list. Failed or empty responses keep the last good list for that account and retry after a minute on the next status request. **Reload Models** requests an immediate retry on supported runtimes. The app groups models by provider or subscription, such as OpenCode Go and OpenCode Zen. When a client explicitly requests authentication during model discovery, the picker marks it **Not signed in**. With Job Isolation on, this reflects the client inside the container, even if sign-in succeeded on the host. Older runtimes and clients that do not report a sign-in error may show only **Default** or free models. Older runtimes may only list ACP models. Runtime 0.1.3 and earlier don't report models.
- Client update badges compare installed registry releases or npm package versions with available releases. Externally installed CLIs without npm metadata may have no version badge. Runtime 0.1.1 and earlier require an upgrade for paired sign-in and registry management.
- In **Agents**, select **Run on**, choose a paired machine, then confirm **Send Agent**. This copies the name, personality, tone, instructions, supported provider and model. Open the profile under the machine's Agents section for its persistent private working directory. In a linked project, use **Run as** to assign the personal agent to that working copy. Local histories, credentials, hooks, memories and schedules stay on the original device.
- Link one existing folder under `~/.local/share/rxcode/workspaces` or clone an HTTPS or SSH repository there. See [Private repositories](#private-repositories) to choose GitHub access for cloning, pushing and opening pull requests. The client shows the branch, revision and local changes. The other copies remain independent. File editing is limited to UTF-8 files up to 2,000,000 bytes. File operations reject symlinks, multiple hard links, traversal and stale content revisions.
- Open **Files** or a workspace link in runtime chat to preview a file. Use **Save As** on Mac or **Save to Files** on mobile to keep the original. With `fileRanges`, transfers use the encrypted runtime connection, verify the size and SHA-256 digest, and can resume while the preview stays open. Closing the preview removes its temporary copy. Older runtimes only support files up to 2,000,000 bytes. Large files on slow disks may time out during the initial checksum.
- Each linked project has its own task board under `~/.local/share/rxcode/boards`, outside the working copy. Reading requires `projects` and editing also requires `modify`. Boards have a 2,000,000-byte limit. If another device saves changes first, reload the board before editing again. Older runtimes need an update to support `taskBoards` and `modifyTaskBoards`.
- Reopen remote work from **Conversations** on the machine or the Mac project sidebar. With project and conversation access, the Mac groups threads by explicit project ID or a unique match on the Flowcy project or Git origin. Conflicting or ambiguous matches stay under the paired machine. Older runtimes support only explicit project IDs. Use **New Remote Chat** in the local project's menu to start a thread on a matched machine. Direct iPhone and iPad connections use the same project chat layout as Mac connections.
- Linux keeps the authoritative run journal. New hosts page conversation history and track reads per device. Older hosts use run listings and parent links. Opening a thread observes active work. Approval requests expire after ten minutes. A restart marks uncertain work interrupted. Review changes before resuming. A repeated submission with the same ID and contents returns the accepted run.
- On hosts advertising `permissionModes`, personal and coding agents default to **Auto** when the submitting device has `approve`. Codex and Claude Code use native review. ACP clients use Auto when they advertise it. Choose **Ask** for interactive approvals.
- Use `rxcode share 3000` to expose a specific loopback development service to preview-authorized peers for one hour. `rxcode unshare 3000` closes access. Share only services suitable for those users.
- Inspect `rxcode runs`, `rxcode agents`, `rxcode skills`, `rxcode mcp`, `rxcode logs` and `rxcode status` locally. Output may contain private project material. Do not post it publicly.

### Sharing from Mac

Select a paired Linux machine in **Coding Agents**, **Skills** or **MCP Servers**. **Installed on this Mac** suggests missing items. Client suggestions include Codex, Claude Code and compatible ACP releases. Marketplace items use the published configuration and a separate sign-in on Linux. Custom servers with Mac-specific settings require manual setup.

For portable local items, use **Share to Runtime** and review the copy before applying it. Choose a coding client for skills. On hosts with `mcpProxy`, MCP servers apply to all coding clients. Mac edits stay local until you update the copy. Removing a runtime copy keeps the Mac installation.

- For a standalone skill, confirm it works with `SKILL.md` alone. For companion files, choose a folder with the matching `SKILL.md`. Hosts with `skillBundles` accept up to 64 portable text files totaling 512 KiB, including at most 64,000 bytes of instructions. Review scripts before sharing. Binary assets are unsupported.
- Portable MCP copies support a Linux executable name with no arguments or just `--stdio`, or a supported public HTTPS endpoint. Check that dependencies are available inside the Linux job. Project restrictions, credentials, custom environment variables and the Mac IDE listener prevent copying.

### Skill and MCP marketplaces

With the `agents` permission, open **Skills** or **MCP Servers** for the Linux machine and browse the marketplace. Review the publisher, instructions and launch command or URL before installing.

- Skills apply to the selected coding agent across projects and accounts. Marketplace installation adds published `SKILL.md` instructions to each turn, up to 64,000 UTF-8 bytes. Use **Share to Runtime** for supported companion files.
- With `mcpProxy`, install each MCP server once. The runtime exposes `mcp_search_tools`, `mcp_get_tool` and `mcp_use_tool` through the bundled `rxcode-ide` stdio bridge. A client needs stdio support even for HTTPS servers. When old installations share a name, each client keeps its own matching entry until the conflict is resolved. Older hosts retain client-specific installation and need an update for shared connections.
- HTTP and SSE endpoints require HTTPS. Choose **Authenticate** for marketplace credentials or **Sign In** on a manual HTTPS server. OAuth uses the paired device’s browser. Some providers require a bearer token or API key instead. **Sign Out** clears the runtime connection for all agents. The runtime encrypts connection credentials using its identity and excludes them from resource replies. Protect the identity and configuration together.
- Stdio commands must be executable on the server by absolute path or through the service's `PATH`. Only install trusted programs. A server receives its configured environment and arguments, and other processes in the same job may be able to inspect them. Keep secrets out of plaintext server definitions, profiles and skills.

### Project delegation and Agent messages

Written personal chat automatically exposes the built-in `rxcode-ide` tools on each turn, including when resuming a conversation. Keep this server name available. The coding client must support stdio MCP. Project delegation works even if the chat client omits `agentTools`. Those clients receive public text updates and streamed replies. Tapbacks, images, attachments and private model text require rich chat delivery.

- **Access projects** and **Execute tasks** enable project and thread lookup through `ide__get_projects` and `ide__get_threads`. For delegation, a trusted administrator can open **Paired Devices and Permissions**, select the submitting device and enable **Manage agents, skills and MCP**. This also grants agent administration. Send a new message after changing access. The agent gets instructions to explain missing access when asked to delegate.
- Ask the agent to work in a linked project or name an existing project thread. It can use `ide__agent_spawn_subagent` and `ide__agent_jobs` on this runtime. A new worker uses the agent's model without a second profile. An existing thread keeps its provider and working directory. A busy thread queues the request.
- **Approve actions** is separate from delegation. With this permission, project workers default to **Auto**. An explicit **Ask** on the parent or target thread takes precedence.
- In Auto, the runtime instructs project agents to proceed with routine edits, builds and tests and to request approval before destructive operations. The provider decides which actions to escalate and can run a command without asking. ACP clients without an Auto mode keep interactive approvals. The runtime forwards remaining approval requests to you. **Allow Once** applies only to the current request.
- Workers receive `ide__assignment_report` and `ide__assignment_check_later`. Progress and final reports return to the original personal conversation. The agent can continue or cancel a job by ID. Removing delegation access cancels outstanding jobs for that device. The **Subagents** page also supports the separate manual workflow with another profile.
- With rich chat delivery, the host records successful `ide__agent_send_text`, `ide__agent_tapback`, `ide__agent_send_image` and `ide__agent_send_attachment` deliveries. Plain model text stays out of the personal transcript. A personal agent can send files under its own directory or use `job:<job_id>/<relative path>` for its linked project. The host snapshots each file (up to 25 MiB) under `sent-files` outside the workspace. Paired clients download from the online host over the encrypted relay, verify the digest and cache the file. There is no cloud upload or delegated account token.

### Personal agents on Linux

In **Agents**, choose **New Agent** and select the host in the **Runtime** picker. Profiles on paired servers appear alongside other agents with a **Remote** badge and the host name. On iPhone or iPad you can create and chat with these agents without pairing a Mac. Install and sign in to Codex, Claude Code, Antigravity CLI (`agy acp`), OpenCode or another supported ACP client first. The runtime uses the client's account and model. No local model weights are required.

The status response includes a `capabilities` list for the host and `permissions` for the current device. Both apps check these before offering an action. Older hosts can omit the list and report optional features with their original fields.

In the iPhone share sheet, choose **RxCode Mobile**, select the agent and tap **Queue**. Open RxCode to start a new chat. To share images or documents, the runtime must advertise `agentSharedFiles`, have a relay configured and grant the phone Projects, Execute and Modify. Older hosts and phones without Modify can still share text and links. Each batch can include up to ten nonempty files of 25 MiB each. RxCode uploads encrypted bytes using presigned storage and sends transfer tickets over the encrypted relay. The runtime downloads and verifies the entire batch before placing it in a new `Shared-<UUID>` folder in the agent’s working directory. Files remain there for follow-up questions. The provider needs tools that can read the shared file formats.

Tap the agent’s name on iPhone or iPad to open its actions. **Agent Model** opens a sheet for choosing a model from Codex, Claude Code or an installed ACP client. Saving reloads the current profile and changes only the client and model. **Avatar Studio** offers presets, a photo picker and design with a paired Mac. Runtimes with `agentAvatars` store the look ID. Hosts with `agentArtwork` also store a compact portrait or animation that other devices download by revision. Select an existing custom look again on the Mac and save to share it. Older hosts may show the symbol on devices without matching artwork.

Paired devices need Projects and Execute to chat. For an existing phone, open **Paired Devices and Permissions** on an administrator’s device, select the phone by its key prefix and enable **Manage agents, skills and MCP**. Tap **Refresh Access** on the phone. Hosts with `agentInvites` also offer this optional permission when confirming a new pairing on Mac. It permits profile and memory edits, schedules, events and subagent assignments. **Events** manages hooks that start a follow-up when a run finishes. Deleting a profile removes its schedules and hooks and retains its files and run history. Finish or stop active runs and assignments first.

**Email** opens the signed-in Flowcy account’s mailbox for this agent on this runtime. The phone and Mac manage the address and inbox directly. The runtime receives no Flowcy credentials.

On hosts with `agentApps`, **Apps** reads the agent’s `rxcode-apps.json` in its private folder. It accepts up to 32 native mini app definitions with distinct UUIDs. The phone can display native views on its own. For a Swift or JavaScript handler, choose **Add to Mac for Review** on the Mac or a paired phone. The Mac must also be connected to that runtime. The usual code review and approval step precedes execution. The Mac manages running apps, their refresh intervals and stopped state. Removing an installed app leaves the original definition on Linux.

On iPhone, iPad and Mac, personal Agent Chat uses the runtime's encrypted relay for sending messages, loading history, receiving replies and handling approvals. If the relay is unavailable, the chat never falls back to the direct HTTP address. For a direct-only pairing, enable the relay on the runtime and pair again. Project threads and runtime management still prefer a configured direct address.

When you reopen a personal chat from **Agents**, the app shows the last saved conversation while it checks for updates. You can read cached messages offline.

Changing **Agent Model** keeps the open conversation and draft. Models in the same client share its session. On hosts with `agentModelSwitching`, choosing a different client keeps the same conversation and supplies recent messages to that client on the next turn. Switching back resumes that client's own session when available on the same account. Older hosts need an update to continue across clients.

On iPhone and iPad, **Live Browser** shows the latest screenshot the active personal agent shares. A host with `agentLiveBrowser` asks browser-capable agents to replace `.rxcode-browser-<run UUID>.jpg` in their working directory after page changes (up to 512 KiB and 2048 pixels per side). The viewer needs Projects and Execute access. It stays in the waiting state until the agent publishes a frame. The runtime removes the file at the end of the turn and on recovery after an interruption.

**Delivered** means the runtime has saved the message. **Read** shows when the provider first acknowledged it. Older hosts can show Read without a time once the provider responds. On hosts with `agentFollowUps`, you can send another message while the agent works. It waits for the preceding turn to complete successfully.

On hosts with `agentChatRecovery`, send your next message in the same chat after an interruption or a restart. If the provider session is missing, Linux starts a new thread with recent messages from that conversation. If the provider rejects a saved thread ID before the turn starts, Linux can retry once in a fresh thread. The chat keeps its full history. Interrupted requests and queued work interrupted by a restart stay in the transcript until you decide what to do next. **New Conversation** starts with a clean history.

Linux saves the public messages for each personal conversation under `~/.local/share/rxcode/agent-history/<agent ID>/<conversation ID>/`, outside the agent's working directory. These plaintext files include written messages and voice transcripts. Tool output, approval records and provider session IDs stay out of the copy. The runtime rebuilds missing copies from its run journal, including chats created before the update. Removing the profile retains its chat history.

If Docker fails before the agent starts, open **Job Isolation** on the machine and choose **Check Again** after restoring Docker access. Once Docker shows **Ready**, resend the failed message. Older hosts without a usable session may require a new conversation. In that case the composer warns you before sending and the earlier conversation remains in **Activity**.

On iPhone and iPad, the phone button starts a live Codex voice call. It uses the same call screen as a call to an agent on a Mac. Codex must be installed on the runtime and signed in with an account that can use Codex voice. Codex speaks for every agent, whichever client answers the agent's messages. Audio travels between the phone and OpenAI. The runtime starts the session, runs the tools, and saves the transcript in the same conversation. A pending approval returns you to the chat. The call ends if the runtime loses contact with the phone for 45 seconds.

The button is unavailable on iPhone and iPad until the runtime supports `voiceCalls` and has Codex installed. Calls from the Mac app are turn-based. Speech recognition and playback run on the Mac, which needs a language supported by on-device dictation. Both kinds of call require microphone access.

The agent’s actions menu also includes **Memory**, **Subagents**, **Schedules**, **Events** (hooks) and **Activity** (run history).

- **Memory** opens the same views as for an agent on a Mac: notes, NoSQL documents and a graph. The host stores all three in its data folder. Each turn includes the latest notes and profile instructions, including turns from scheduled tasks and hooks. On hosts with `agentMemoryDatabase`, agents can also save notes, search and change documents, and link entities in the graph through the `rxcode-ide` tools. Documents use SQLite. Devices need Projects and Agents access to view memory. Removing an agent deletes its memory. Hosts without `agentMemoryDatabase` keep a single note and need an update for documents and the graph.
- **Subagents** requires a runtime with `subagents` support. Choose **Assign Task** and another agent on the same host. The helper runs with its own model, instructions and memory in its agent folder or a linked project. Open the assignment to follow progress, answer approvals or cancel it. Assignments stay separate from personal chats and do not trigger hooks.
- **Schedules** can run once, hourly, daily or weekly in the saved time zone. The service checks every 15 seconds, waits for active work in the same agent or workspace, and combines missed intervals into one run.
- Hooks follow this agent’s completed, failed or interrupted runs in the selected folder. In a project they can also follow runs that end with an unclean Git working copy. Follow-ups include the tail of the run output. Hook runs cannot trigger more hooks.
- Background work uses the usual approval policy and may incur provider charges even when all devices are offline. Revoking the scheduling device or removing its required permissions disables its rules. Review the rule and save it again on an authorized device to resume.
- Use Run History to review background replies or pending approvals. Personal chat stays separate. Existing Mac schedules and hooks are not imported.

## Agent terminals

An agent you chat with can open a terminal for a program that needs one, such as an installer, `sudo` or a command line sign-in. The chat shows a card. Select it to watch the live terminal and type in it yourself. This needs a runtime and an app that both support agent terminals, and the `projects`, `execute` and `approve` permissions.

- The agent reads the screen and types on its own. The approval settings of the conversation decide whether it asks first.
- For a password or another value, the agent opens a sheet. Your answer goes straight into the terminal. The agent doesn't receive it, and a value of four or more characters is masked if the program prints it.
- For a browser sign-in, choose **Open** on the sheet. If the sign-in page returns to `localhost`, the app takes that request on your device and passes it to the program over the encrypted connection. The page must name its return address, for example as `redirect_uri`. Keep the app open until the sheet closes.
- With [job isolation](#job-isolation), the terminal runs inside the job's container.
- A conversation can have four terminals open. They close when the agent finishes its reply. Group chats, helpers and voice calls have none.

## Private repositories

For a `https://github.com/owner/repository` project, choose **GitHub Access** when cloning or use the key button in a project chat (**… → GitHub Access** on iPhone). This requires a runtime advertising `githubAccess` and a paired device with project and modification permissions. Finish active project runs before changing or removing a sign-in.

- **Runtime Default** uses Git as configured on Linux. A public clone can succeed without giving the agent access to push.
- **Personal Access Token** uses your GitHub identity. Limit the token to this repository and grant write access to **Contents** and **Pull requests**. Existing HTTPS clones pick up their saved token on the next project run.
- **Flowcy GitHub App** uses the installation linked to your Flowcy account. Give the installation access to the repository and both write permissions. Flowcy issues an installation token limited to that repository. The runtime renews it during active jobs for up to 30 days. Use **Reconnect** for another 30 days. The runtime never receives the Flowcy account bearer.

Project jobs use Git's credential helper and a project-specific GitHub CLI configuration. When `gh` is absent, the agent can push a branch and run `git flowcy-pr` with a JSON object on standard input containing `title`, `head`, `base` and optionally `body` and `draft`. Branch rules and token permissions still apply. The runtime stores credentials under `~/.local/share/rxcode/git` in owner-only plaintext files. Isolated jobs receive a read-only directory with the current credential. The renewal grant stays outside that mount. **Remove Sign-In** clears this project's saved credentials. Revoke compromised tokens or remove installation access on GitHub separately.

For other hosts, a refused clone opens the Git sign-in page. Runtime 0.1.3 and earlier need an update first.

- For an HTTPS address, enter a username and an access token. The clone's Git configuration reads the saved file so agents can fetch and push. Later clones from the same non-GitHub host reuse the newest sign-in.
- For an SSH address, the page shows a public key that the runtime created. Add it to your account on the host, then choose **Try Again**. The private key is `~/.local/share/rxcode/git/id_ed25519`. The runtime accepts the host key of a server it has never contacted and refuses one that changed.

Runtime data lives under `~/.local/share/rxcode` in owner-only directories. The identity file is mode 0600. Journals and configuration are plaintext on disk. Use encrypted storage as needed. With [job isolation](#job-isolation) turned off, provider tools and MCP processes run as the Linux user and can access that account's files and network. Workspace path checks apply to the file API. They do not sandbox code execution. Only grant execution, agent administration or device administration to trusted people.

## Releases and maintenance

The Linux package pins swift-crypto 3.15.1 and uses CryptoKit on Apple. No local SDK checkouts are required. CI builds static Swift standard-library archives on Ubuntu 22.04 and smoke tests Ubuntu 22.04 and Debian 12. The runtime workflow can attach assets to an application release or create a separate draft and publish a `runtime-vX.Y.Z` prerelease from main. The local release script accepts `./scripts/release.sh runtime-v0.1.8` to dispatch that workflow on main without changing the app version or Sparkle feed. Platform release filters skip runtime-only tags. Coordinated application publication still follows the existing application release process.

The protected GitHub environment `runtime-release` needs `RUNTIME_KEY_ID` and a dedicated Ed25519 PEM secret `RUNTIME_SIGNING_KEY`. Pin the matching raw 32-byte public key under that ID in `RuntimeDistribution.trusted` before building both clients and runtime. Keep both public keys during rotation. The signing job checks the archive pair using the built verifier. Each preview key is used once and is restricted to the `runtime-vX.Y.Z` release in its ID on the preview channel. Future releases and stable updates require a separate signing key and a new public key pin. Never commit a private key. Sparkle keys are separate.

Managed systemd installations use a stable signed manifest from the `runtime-stable` release. Manual is the default. Scheduled and automatic checks require a managed installation with configured trust. For offline upgrades, place the signed stable manifest and signature next to the archive, then run `rxcode update --from-archive /absolute/path/to/archive.tar.gz`. Maintenance takes an installation lock, checks for active work, pauses admissions, snapshots state, activates the new version and checks identity and version. A failed readiness check restores the old version and records the failed candidate.

## Verification record

Version 0.1.1 passed the runtime and service tests on native ARM64 and emulated x86_64. The app's SSH update script ran against the published ARM64 0.1.0 in a disposable Ubuntu 22.04 container with a systemctl test double. It kept the identity and pairing, refused a tampered archive and a busy runtime, and restored the previous version when the new service didn't start. Updating under a real systemd user session and an agent repair of a real server are untested. The provider results below are from 0.1.0.

Local validation of 0.1.0 used Swift 6.2.4 in Ubuntu 22.04.5 Docker containers on Apple Silicon, native ARM64 and emulated x86_64. Real Linux provider binaries ran against loopback model fixtures with disposable authentication values. No production account was used.

| Provider | Installation exercised | Provider authentication | Stream | Approval and Git edit | Interrupt and resume |
| --- | --- | --- | --- | --- | --- |
| Codex 0.180.0 | Linux binary from npm | Fixture only | Passed | Unverified | Session ID captured, resume unverified |
| Claude Code 2.1.358 | Linux binary from npm | Fixture only | Passed | Unverified | Session ID captured, resume unverified |
| OpenCode 1.19.6 (ACP) | Linux binary from npm | Fixture only | Passed | Passed | Scripted ACP interrupt and follow-up tested, live resume unverified |

- Job isolation was tested with Docker 27.5 on ARM64, with the runtime in an Ubuntu 22.04 container as an unprivileged user. A scripted agent could not see other files of the account. Codex 0.180.0 opened a session and OpenCode listed its models, both signed out. Rootless Docker, x86_64 and a signed-in job are untested. To repeat, install the clients under a temporary HOME that Docker can mount and set `RXCODE_TEST_DOCKER=1`.
- Run `swift test --package-path Runtime` and `(cd Runtime/service && go test ./...)`. Optional provider and cross-OS tests require fixtures. Run `Integration/providers.sh` only from a disposable package copy with a temporary HOME and test binaries.
- The two-identity test used an Apple client on macOS, a direct Linux HTTP endpoint and the repository's WebSocket relay on loopback. Both CPU variants completed an OpenCode personal agent task, recovered the pending approval, rejected a second decision and returned the Git change. The preview test retrieved a loopback HTTP response through both routes and rejected closed and unauthorized streams. Scripted process tests also cover child cleanup, revocation during a pending approval, concurrent decisions and retrying the same encrypted submission.
- To repeat on a Mac with Docker, prepare a test-only directory containing an extracted archive under `standalone/`, Linux OpenCode at `bin/opencode` and a Linux build of `relay-server` named `relay`. Run `bash Runtime/Integration/handoff.sh arm64 /path/to/fixture` or use `amd64`. Only public client keys are exchanged with the disposable container.
- For a direct project handoff on an Apple Silicon Mac with Apple container, run `bash Runtime/Integration/direct-handoff.sh /path/to/runtime-linux-arm64.tar.gz` with a trusted local archive. The test publishes port 38151 on Mac loopback, disables the relay and uses a scripted ACP client in a disposable Linux home. Two macOS identities verify submission retries, shared history, approval from either peer, follow-up turns, file ranges, recovery after a service restart and permission changes. No provider sign-in or physical phone is required.
- To exercise download fallback, run `bash Runtime/Integration/download-handoff.sh /path/to/runtime-linux-arm64.tar.gz` on an Apple Silicon Mac with Apple container and Go. The test uses ports 38151 and 38152 on loopback. It restarts a disposable host without its download listener after two direct ranges and checks the remaining relay ranges and final bytes.
- Both architectures ran as an unprivileged account in Ubuntu 22.04 and Debian 12 with identity persistence across service restarts. The Android JVM protocol tests matched a CLI invitation, read status and rejected reuse on both CPUs. The Android app has no runtime UI yet.
- A disposable signing key verified both local archives. `Integration/rollback.sh` exercised a signed offline upgrade, a failed service replacement, restoration of identity and permissions, and failed-version suppression on ARM64 using a systemctl test double. Run this only in an isolated container with a writable test copy at /work and the source mounted read-only at /source.

Outstanding acceptance work includes stable release signing, clean SSH onboarding, real systemd boot and recovery, physical phone handoff across networks, production provider authentication, and WebKit navigation, WebSockets and load testing. See the [migration handoff](../docs/runtime-parity-migration.md#handoff-log) for provider, account linking, file transfer and workspace checks. Background notifications, preview traffic isolation and Android app integration remain incomplete. This build is unsuitable for production deployment.
