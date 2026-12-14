# Integrations and Settings

Settings collect app preferences, agent configuration, command management, integrations, and mobile sync.

## General

General settings include theme, font size, notifications, menu bar behavior, search indexing, and memory settings.

## Message

Message settings control chat display, focus mode, attachment previews, default model, default effort, and default permission mode.

**Sending During a Response** decides what a message sent while the agent is still responding does: wait in the queue until the response finishes (the default), or steer into the running response immediately. Steering works with agents that accept input mid-response, such as Claude Code and Codex; otherwise the message stays queued, and each queued row still offers steer, interrupt-and-send, and remove.

## Commands

The Commands tab manages slash commands and saved shortcuts. Use JSON import and export to move custom entries between machines.

## GitHub and Autopilot

Use the import button in the sidebar to sign in with rxlab and import GitHub repositories. After sign-in, RxCode can list repositories available through the GitHub App and clone them as projects.

## Mobile Sync

Pair a mobile device from **Settings -> Mobile**. Paired devices can follow active sessions, view progress, receive notifications, and send remote actions supported by the desktop app.

## MCP and ACP

MCP settings manage Model Context Protocol servers. ACP settings manage installed ACP clients and their availability. Use **Manage** on an installed client to install a specific version, update to the latest registry release, or **Sign In** with one of the methods the client advertises (browser sign-in, an API key saved to the client's environment, or an interactive Terminal login).
