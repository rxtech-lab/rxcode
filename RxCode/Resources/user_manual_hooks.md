# Global and Project Hooks

Hooks run commands or built-in actions when a chat session starts or stops, or
before you commit changes in the Git dialog.

## Where to configure

Open **Settings → General → Hooks → Manage Hooks…**. Choose **Global Hooks**
to apply a hook to every current and future project in this workspace. You can
do this before adding your first project. Choose a project by name or path to
manage hooks for that project alone.

Choose **Add Hook** to create a hook, or select an existing hook to edit it.
**Apply** saves changes only for the selected scope. **Cancel** discards them.
Disable a hook to keep its configuration without running it.

## How the scopes work together

- For each trigger, global commands run first, followed by project commands.
  The same order applies to all Before Commit checks. Each list keeps its own order.
- Code Review, Commit & Push, Send Message, and Clear Thread Temporary Files
  each run at most once per stop. If both scopes enable the same action, the
  project configuration takes precedence.
- Relative paths use the project root for session commands and the selected
  checkout for commit checks. An absolute path points to the same location
  in every project. Check the command and any environment presets before
  enabling them globally.

## Triggers

- **Before Session Start** runs once on the first turn of a new thread.
  Command output becomes context for the agent.
- **Before Session Stop** runs when streaming stops. A command that exits
  with a nonzero status can send its output back to the agent for up to three
  attempts to fix the problem.
- **After Session Stop** runs after the thread is finalized. Command output
  appears in chat without starting another turn.
- **Before Commit** runs when you commit or amend in Flowcy’s Git dialog.
  The first failed check stops the commit. Click **Before Commit** to edit
  project checks or the globe button beside it to edit global checks.

Session commands use `/bin/zsh -lc`. Their cards show progress, output, and
success or failure in chat on desktop and mobile.

## Clear Thread Temporary Files

Choose **Add Hook → Clear Thread Temporary Files** and click **Apply** to enable
automatic cleanup. After a successful turn with no queued messages or background
tasks, Flowcy permanently deletes the thread's managed scratch folders and all
their contents, including files from earlier turns. A global cleanup hook does
this for every project in the workspace. This cannot be undone. Keep anything
you want to save outside those folders.

Cancelled and failed turns skip cleanup. Older temporary paths mentioned in
shell commands remain available for manual review.
