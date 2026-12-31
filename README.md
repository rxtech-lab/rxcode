# RxCode

**A native macOS command center for AI coding agents.**

RxCode brings Claude Code, Codex, and Agent Client Protocol (ACP) clients into one SwiftUI workspace. It keeps the real agent runtimes underneath, but gives them a project-first desktop UI with streaming chat, permission approvals, Git context, run commands, natural-language search, mobile sync, and briefing views.

![Platform](https://img.shields.io/badge/platform-macOS%2026.0%2B-blue)
![Swift](https://img.shields.io/badge/Swift-6.x-orange)
![License](https://img.shields.io/badge/license-Apache%202.0-green)
[![Discord](https://img.shields.io/badge/Discord-Join%20Chat-5865F2?logo=discord&logoColor=white)](https://discord.gg/ytt8SjRRNN)

<p align="center">
  <img src="website/public/screenshot/screenshot1.png" alt="RxCode showing an active coding session with a diff and streaming response" width="900">
</p>

## Why RxCode

AI coding agents are powerful, but their best workflows are still scattered across terminal sessions, editor windows, branch checkouts, and chat history. RxCode keeps those pieces in one native Mac app:

- Choose Claude Code, Codex, or an ACP client per session.
- Run commands and project tasks without leaving the editor.
- Work with multiple agents at the same time, backed by Git worktrees.
- Search all sessions with natural language.
- Let Apple's Foundation Model handle lightweight local summarization tasks when available.
- Review what changed through a persistent briefing and change-tracking panel.
- Pair RxCode Mobile through end-to-end encrypted sync.

## Screenshots

| Workspace | Native macOS UI |
| --- | --- |
| <img src="website/public/screenshot/screenshot1.png" alt="Active RxCode coding session" width="430"> | <img src="website/public/screenshot/screenshot2.png" alt="RxCode native macOS workspace" width="430"> |

| ACP clients | Run commands |
| --- | --- |
| <img src="website/public/screenshot/acp1.png" alt="RxCode ACP client session" width="430"> | <img src="website/public/screenshot/run-profile.png" alt="RxCode run profile controls and command output" width="430"> |

| Open in editor | Track changes |
| --- | --- |
| <img src="website/public/screenshot/openineditor.png" alt="RxCode editor menu with Cursor, VS Code, Zed, Xcode, Finder, Terminal, and Warp" width="240"> | <img src="website/public/screenshot/changes-track.png" alt="RxCode thread change-tracking panel" width="430"> |

## Agent Runtime Support

RxCode supports both first-party CLI agents and ACP-compatible runtimes:

- **Claude Code**: stream chats, approve tools, inspect diffs, and keep Claude Code sessions attached to project history.
- **Codex**: run Codex in the same workspace with model, effort, permission, and usage controls.
- **OpenCode and more ACP clients**: install and run compatible clients such as OpenCode, Gemini CLI, and other registry agents.
- **Cursor and editor handoff**: open projects and files in Cursor, VS Code, Zed, Xcode, JetBrains IDEs, Finder, Terminal, or Warp.

<p align="center">
  <img src="website/public/screenshot/acp2.png" alt="RxCode Settings window showing ACP client registry installation" width="760">
</p>

## Run Commands Inside RxCode

Run profiles let you keep repeatable project commands close to the chat. Define build, test, dev-server, or custom shell tasks, launch them from the toolbar, and inspect output inside RxCode instead of switching to a separate terminal.

The app also includes a SwiftTerm-powered terminal for interactive work, slash-command flows, and quick command shortcuts.

## Develop Swift Extensions in Chat

In a project chat, ask “Create a service extension named `shout` that uppercases its input. Load it and test it with `hello`.” The agent creates an editable Swift file at `.rxcode/extensions/shout/Extension.swift` in the chat’s worktree. RxCode builds and signs a sandboxed ExtensionKit service with your Mac’s Xcode toolchain and a local signing identity.

If the contributor needs enablement, RxCode opens the macOS extension manager in the originating chat. Turn on the named contributor there. Reload resumes automatically. To try a change, ask “Add an exclamation mark, reload `shout`, and test `hello` again.” The agent receives the running service’s reply in chat.

Each extension folder also gets a `README.md`. If you add a square `icon.png`, RxCode packages it with the README on every reload. Settings → Extensions shows each enabled extension with its icon, or a default icon if it has none. Click an extension to read its README. The same page lists the plugin API this RxCode build supports. API 1.0 development contributors continue to use the legacy service point. Debug builds enable API 2.0 by default for manifest permissions, native scenes and signed archive development. See the [extension development and distribution guide](docs/extensions.md).

## Open a project chat draft

On macOS, a link navigates to a new chat in the project's workspace window and fills in an editable prompt. Review it and press Send when ready. If that project's new chat already has a draft, FlowcyCode keeps it and asks you to send or clear it before reopening the link.

```text
rxcode://chat?git=https%3A%2F%2Fgithub.com%2Fowner%2Frepo.git&prompt=Review%20the%20onboarding%20flow
```

Percent-encode each parameter separately, using `%20` for spaces. Supply exactly one `git` URL and one nonblank `prompt` of up to 32 KiB in UTF-8. FlowcyCode compares the GitHub owner and repository with each local project's Git origin, checking the current workspace first. HTTPS and SSH remotes can match each other. If no checkout matches, add the project and reopen the link.

## Concurrent Chatting With Git Worktrees

RxCode is built for parallel agent work. You can open multiple project windows, keep streams running in the background, and attach sessions to Git worktrees so each agent can work on an isolated branch.

That makes it practical to ask one agent to update UI, another to fix tests, and another to inspect implementation details while the main repository stays readable.

## Natural-Language Global Search

Use the global search overlay to find prior agent work by meaning, not only by exact text. RxCode indexes local thread history on device, ranks results semantically, and can surface matching snippets from archived and active sessions.

## Local Lightweight AI With Apple Foundation Model

When Apple's Foundation Model is available, RxCode can use the local LLM for lightweight tasks such as session titles, response summaries, notification summaries, and commit-message suggestions. Larger coding turns still run through the selected agent runtime.

## Briefing And Change Tracking

The briefing section keeps you oriented when several sessions are moving at once. It summarizes what changed, keeps branch-level context visible, and pairs with the thread change panel so you can see files, additions, deletions, and session outcomes without reopening every chat.

<p align="center">
  <img src="website/public/screenshot/changes-track.png" alt="RxCode thread review panel listing files changed by an agent session" width="520">
</p>

## Desktop Widgets

On macOS, open **Edit Widgets**, search for **RxCode**, and add **Project Tasks**, **Ongoing Tasks**, or **Agent Usage**. Each supports small, medium, and large sizes. Use **Edit Widget** to choose a project or an agent in the workspace most recently used in RxCode.

Project Tasks shows open tasks and story progress (medium and large). Ongoing Tasks shows agent-owned runs, excluding queued tasks and runs that need attention. Click a task to open its project board. Agent Usage shows cached Claude Code and Codex limits; ACP clients appear with a “Limits not reported” status because the current ACP integration does not expose quota data. Snapshots update while RxCode is running, and timestamps remain visible when the app is closed. WidgetKit controls refresh timing.

## Mobile App

RxCode Mobile mirrors the desktop workspace over an end-to-end encrypted sync channel and is designed to support the same core workflows as the desktop app. From your phone you can browse projects, search threads, start or follow agent sessions, review briefings, manage synced desktop context, and preview a website running on the host machine through the in-app browser.

| Projects | Search | New session |
| --- | --- | --- |
| <img src="website/public/screenshot/mobile-screenshot-1.PNG" alt="RxCode Mobile projects list" width="190"> | <img src="website/public/screenshot/mobile-screenshot-2.PNG" alt="RxCode Mobile natural-language thread search" width="190"> | <img src="website/public/screenshot/mobile-screenshot-3.PNG" alt="RxCode Mobile starting a new agent thread" width="190"> |

| Live chat | Host preview | Briefing |
| --- | --- | --- |
| <img src="website/public/screenshot/mobile-screenshot-4.PNG" alt="RxCode Mobile live agent conversation" width="190"> | <img src="website/public/screenshot/mobile-screenshot-6.png" alt="RxCode Mobile in-app browser previewing a host website" width="190"> | <img src="website/public/screenshot/mobile-screenshot-5.PNG" alt="RxCode Mobile briefing view" width="190"> |

## Coming Soon: RxCoding Agent

RxCoding Agent is a planned UI-first coding agent built purely in Swift. It will use the endpoint you provide to code through RxCode's native interface, while keeping the app's project browser, permission flow, run profiles, briefings, and mobile sync as the control surface.

## More Features

| Feature | Description |
| --- | --- |
| **Permission approvals** | Risk-aware approvals for tool calls, with diff previews where available. |
| **MCP configuration** | Configure MCP servers for supported agents from Settings. |
| **GitHub integration** | OAuth device flow, Keychain token storage, SSH key management, repository browsing, and cloning. |
| **File explorer** | Browse files, preview content, edit files, inspect Git status, and insert paths into prompts. |
| **Session controls** | Choose agent, model, effort, and permission mode per session. |
| **Menu bar status** | Monitor active work and Claude Code or Codex usage without opening the main window. |
| **Shortcut buttons** | Save frequent prompts and terminal commands as one-click actions. |
| **Skill marketplace** | Browse and install compatible coding-agent skills from Settings. |
| **Themes and fonts** | Customize accent themes and interface or message font sizes. |

<p align="center">
  <img src="website/public/screenshot/mcp.png" alt="RxCode Settings window showing MCP server configuration" width="430">
  <img src="website/public/screenshot/menubar.png" alt="RxCode menu bar extra showing usage and session progress" width="300">
</p>

## Requirements

- Apple silicon and macOS 26.0 or later
- At least one supported agent runtime:
  - [Claude Code CLI](https://docs.anthropic.com/en/docs/claude-code)
  - Codex CLI
  - An ACP-compatible client installed from Settings or configured externally
- Xcode with the Swift 6.2+ toolchain to build from source

## Installation

1. Download the latest RxCode release from [GitHub Releases](https://github.com/rxtech-lab/rxcode/releases).
2. Move `RxCode.app` to `Applications`.
3. Launch RxCode and connect your agent runtimes from Settings.

**Settings → Components** shows the download size and version of each optional component. The app includes compact avatars. You can install full pet animations, the iOS Simulator Design Player and the local MLX text and decision runtime on demand. Installed components work offline. Removing a component keeps your projects, custom pets and downloaded models.

If macOS blocks the first launch, open **System Settings -> Privacy & Security** and choose **Open Anyway** for `RxCode.app`.

## Build From Source

Open the project in Xcode. SwiftPM resolves the shared SDK automatically.

```bash
open RxCode.xcodeproj
```

Build from the command line:

```bash
xcodebuild -project RxCode.xcodeproj -scheme RxCode -configuration Debug build
```

Create a release build:

```bash
xcodebuild -project RxCode.xcodeproj -scheme RxCode -configuration Release build
```

## Project Structure

| Path | Purpose |
| --- | --- |
| `RxCode/` | macOS app target with SwiftUI views, services, resources, and integrations. |
| `Packages/Sources/RxCodeCore/` | Shared models, theme, utilities, sync protocol, and core logic. |
| `Packages/Sources/RxCodeChatKit/` | Reusable chat UI, message rendering, input bar, slash commands, shortcuts, diffs, and status line. |
| `RxCodeDesktopWidget/` | Native macOS project task, ongoing task, and agent usage widgets. |
| `RxCodeWidget/` | Widget and Live Activity surfaces for active work and usage. |
| `RxCodeTests/` | App-level XCTest coverage. |
| `Packages/Tests/` | Swift package tests. |
| `website/` | Public website and screenshot assets used by this README. |
| `scripts/` | Build, notarization, Sparkle signing, and release automation. |

## Community

Join the RxCode Discord to ask questions, share feedback, and follow development: [discord.gg/ytt8SjRRNN](https://discord.gg/ytt8SjRRNN).

## License

Apache License 2.0. See [LICENSE](LICENSE) for details.
