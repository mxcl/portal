# Portal 1.0.0-rc.3

Portal is an independent macOS terminal that groups commands into blocks.
Rex Server keeps the shells running. This release candidate supports the specific Rex build
listed in the [README](README.md). The binary stream protocol can change.

## Changes in rc.3

- **Portal → Check for Updates…** now enables after startup. Tab and history
  commands also follow the active window.
- **View** now includes tab navigation, Show All Tabs and full-screen controls.
- The disk image includes an Applications shortcut and the Night Pass background.

## Changes in rc.2

- Portal checks GitHub for updates daily and asks before installing. You can
  disable automatic checks in Settings or choose **Portal → Check for Updates…**.
  If you use rc.1, install this release manually to get the updater.
- Closing the last window with the red button restores its tabs on next launch.
  Closing the last tab with ⌘W opens the session picker next time.
- Claude’s chooser stays in place during terminal capability negotiation.

## Getting started

Install and open Rex first, then open Portal. Run `echo "$REX_BLOCK $$"`.
Quit and reopen Portal, press Up Arrow and run the command again. The block
identifier and shell PID should match. Closing a used tab detaches it. Choose
**Exit Terminal Session** only when you want to end its shell.

- Opening a folder from Finder starts a terminal in that folder. File opens
  never run a script automatically.
- Static Fig completions are available by default. **Settings → Allow Fig
  completion scripts** lets completion definitions run programs as you type.
  Leave it off when working with untrusted projects.
- An attached editor or pager shares the terminal size with other Rex clients.
  Use a separate Rex session for native shell line editing. The Portal shell
  suppresses its prompt and disables line editing.
- The local transcript may omit output printed while Portal was closed. The
  last exit code can still be recovered. Avoid closing Portal during an
  interactive editor session. Reattaching cannot reconstruct the live screen
  from a fresh snapshot.

## Local data

Commands, directories and terminal output can include secrets. Portal stores
plain text under `~/Library/Application Support/RexPortal`. The Rex folder
contains session bindings, bounded VT transcripts and last exit codes. The
Terminal folder contains the session catalog and shared successful command
history. Saved windows in macOS preferences also include command recall data.
The app does not send diagnostics automatically.

| Action in Edit | Effect |
| --- | --- |
| Clear Terminal | Clears completed blocks and requests a screen clear in Rex. Keeps command recall. |
| Erase Session History… | For an idle session, removes Portal’s local transcript and Up Arrow history. Keeps the shell alive. |
| Clear Shared Command Suggestions… | Clears successful commands saved for suggestions across sessions. |

These controls do not erase copies held by other programs, backups or shell
startup scripts. Rex maintains its own state. Quitting Portal preserves sessions.

## Troubleshooting

If setup fails, verify the installed Rex version and open Rex before retrying.
To run the compatibility check from another terminal without restoring windows,
run `"/Applications/Portal.app/Contents/MacOS/PortalTerminalApp" --check`.
If reporting a bug, include macOS and Rex versions, the check result and a
minimal example. Redact paths and identifying details. Avoid attaching raw
journal files, command history or stream credentials.
