# Rex Portal

A macOS terminal with Portal’s command blocks, completions and history. Rex Server
owns each local shell. Each new tab creates a Rex session and records the exact
session and block IDs under `~/Library/Application Support/RexPortal/Rex`.
Closing a used tab detaches it. **Exit Terminal Session** closes its Rex pane.

## Run

Install Rex in `/Applications/Rex.app`. This build was tested with Rex 1.0.1
on macOS with Xcode and Rust. The deployment target is macOS 26.

```sh
./scripts/build.sh
open ".build/Rex Portal.app"
```

The build downloads checksum-pinned Fig completions on first use. It signs the
app and both Rust helpers with the local Developer ID by default. Set
`PORTAL_SIGNING_IDENTITY=-` for an ad hoc local build.

## How it works

The app launches the bundled Rex CLI from Rex.app. A long-lived `rex do` Lua
script uses the Rex control protocol for terminal input, sizes, modes and VT
snapshots. The CLI handles server negotiation. The app targets only its own
saved Rex blocks. Reattachment never resubmits pending input or creates another
shell. Sessions created by older Portal daemons stay with those daemons.

On the tested Rex 1.0.1 build (API 31, exact commit in `RexServer.supported`),
`portal-rex-stream` reads live output via `rex.data.terminal.v1` on the local Rex
Unix socket. The helper validates the handshake and snapshot, then forwards live
VT bytes including OSC 133. There are no periodic screen reads in this mode.
Older tabs can import their polling transcript once.

An unknown build, failed handshake or unrecoverable stream loss selects the
existing CLI screen poller. This requires the Rex control API to remain compatible.
Set `REX_PORTAL_POLL=1` in the app's environment to force polling. Polling can
miss transient updates and uses printable command records visible in Rex scrollback.
The session JSON records the selected backend as `stream` or `poll`. Reopen a
tab to retry streaming once any polling command has finished.

Portal keeps a private local VT journal beside each binding. It trims the journal
from 12 MiB to roughly 8 MiB, favoring complete commands. The shell also saves its
last exit status so a command finishing during a disconnect can be closed on
replay. Output produced while detached can be missing. Treat transcripts, shell
history and session metadata as sensitive. Exiting a session removes its binding,
journal and status file. Quitting the app preserves them.

## Sharing a terminal with Rex.app

Portal requests the grid for its own block when you submit a command or resume
typing. While another client owns the block, streaming follows the actual PTY
dimensions from Rex, so cursor movements use the same coordinates as the shell.
A larger grid may extend beyond the Portal viewport.

The streaming shell uses invisible OSC 133 records. Rex.app can show the initial
shell setup and the running program. At the prompt, Portal owns line editing
and disables shell echo, so use a separate Rex shell for ordinary interactive
work. The polling fallback uses visible records.

## Verify

```sh
swift test
cargo test --locked --manifest-path TerminalHelpers/Cargo.toml
REX_PORTAL_INTEGRATION=1 swift test --filter Rex
```

Run the build first. Integration tests use disposable Rex sessions. They verify
zero screen polls during streaming, force a helper failure, restore both histories,
and recover an exit code across a disconnect. They also check the
shell's parent against the running Rex server PID, change the terminal size,
disconnect during a command, check output and exit status after reattachment,
and switch in and out of the alternate screen.

For a manual check, run `echo "$REX_BLOCK $$"` in Rex Portal. From a separate
terminal, use `rex capture -b BLOCK_ID --trim` and compare the output. Quit and
reopen Rex Portal, then repeat the command to check that the shell PID survived.

## Checking a new Rex build

Run `uv run scripts/probe-rex-stream.py` with the local Rex server running.
The probe is independent of the app. It checks the server build before creating
a disposable session and removes that session on exit. It never attaches to a
user-selected block. It uses the CLI for the control connection and a direct
WebSocket for output. Tickets and resume secrets stay in memory.

On Rex 1.0.1, API revision 31, the observed behavior was as follows.

- Hold a CLI control attachment open and request a terminal ticket using
  [data.connect](https://www.superlogical.com/rex/docs/reference/api). A ticket
  obtained from a CLI invocation that had already exited failed in testing.
- Negotiate `rex.data.terminal.v1` on the local Unix socket at `/api/data`.
  HELLO is byte 0x01 and the 16 decoded ticket bytes. The observed WELCOME
  was 32 bytes starting with 0x81. Treat its next 16 bytes as a secret.
- Initial output starts with a Ghostty snapshot. Subsequent binary output
  preserved OSC 133, carriage returns and overwritten text in the test.
- After an abrupt data socket loss, RESUME (0x02, secret, little-endian
  64-bit count of consumed payload bytes including the initial snapshot)
  recovered exactly the missed output. A clean close instead yielded
  rejection 0x03 on resume. A new attachment delivered another snapshot.
  Absence of literal OSC bytes does not establish what the snapshot encodes.

These observations are specific to the tested build. The probe does not decode
general snapshots or handle backpressure. Check the probe's build guard and
rerun the live tests before extending the app's allowlist.

The cold-start check also compares three fresh snapshots with identical visible
output, varying the OSC 133 command payload and exit code separately. Excluding
the per-connection resize APC, all three were byte-identical on the tested build.
Portal must retain those fields independently to reconstruct command blocks.

Protocol references for comparison include [RexPocket's terminal stream](https://github.com/leizhiyuan/rexpocket/blob/master/core/src/main/kotlin/me/leaver/rexpocket/core/TerminalStream.kt)
and [herdr-mcp's server identity checks](https://github.com/whshang/herdr-mcp/blob/main/crates/herdr-mcp/src/rex_terminal.rs).
The probe was implemented independently.
