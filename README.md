# Portal 0.1.0 beta

A macOS terminal with Portal’s command blocks, completions and history. Rex Server
owns each local shell. Each new tab creates a Rex session and records the exact
session and block IDs under `~/Library/Application Support/RexPortal/Rex`.
Closing a used tab detaches it. **Exit Terminal Session** closes its Rex pane.

## Requirements

- Apple silicon Mac running macOS 26 or later for the arm64 build.
- [Rex](https://www.superlogical.com/rex) installed separately at
  `/Applications/Rex.app`. Open Rex once. The beta checks the local server
  signature and requires Rex 1.0.1, API 31, commit `fd6318a2`. An update can
  prevent Portal from connecting until the new build has been tested.
- Use the default zsh shell. The beta is for local sessions. Keep a regular Rex
  shell available for recovery.

See the [beta notes](BETA.md) for history controls, known limits and diagnostics.

## Build from source

Keep a checkout of [Stargate](https://github.com/mxcl/stargate) at
`../stargate`. Its Terminal directory contains the shared Swift package, Rust
helpers and resources. Release source archives already include this directory.
The release script checks the Git tree ID in Terminal.tree.

Install Xcode with the macOS 26 SDK or newer, Rust with Cargo supporting edition
2024, and Python 3. Use an ad hoc signature for a local development build.

```sh
PORTAL_SIGNING_IDENTITY=- ./scripts/build.sh
open ".build/Portal.app"
```

The build downloads checksum-pinned Fig completions on first use. It signs the
app and both Rust helpers with the local Developer ID by default. Set
`PORTAL_SIGNING_IDENTITY=-` for an ad hoc local build.

## How it works

The app launches the bundled Rex CLI from Rex.app. A long-lived `rex do` Lua
script uses the Rex control protocol for terminal input, sizing and
stream tickets. The CLI handles server negotiation. The app targets only its own
saved Rex blocks. Reattachment never resubmits pending input or creates another
shell. Sessions created by older Portal daemons stay with those daemons.

On the tested Rex 1.0.1 build (API 31, exact commit in `RexServer.supported`),
`portal-rex-stream` reads live output via `rex.data.terminal.v1` on the local Rex
Unix socket. The helper validates the handshake and snapshot, then forwards live
VT bytes including OSC 133. Portal never polls the screen.
The helper tries byte-offset resume after an abrupt socket loss. If it exits,
Portal tries up to three fresh connections to the same block. It never retries
shell input. An unsupported build or failed attachment displays an error.
Existing sessions remain available in Rex.app. Reopen Portal after fixing
compatibility to reconnect. Older sessions need an existing local journal for
transcript replay.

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
work.

## Verify

```sh
swift test
cargo test --locked --manifest-path ../stargate/Terminal/TerminalHelpers/Cargo.toml
REX_PORTAL_INTEGRATION=1 swift test --filter BetaTests
REX_PORTAL_INTEGRATION=1 REX_PORTAL_TEST_APP="$PWD/.build/Portal.app" swift test --package-path ../stargate/Terminal
```

Run the build first. Integration tests use disposable Rex sessions. They verify
raw overwritten output, stop the stream helper to test reconnection, force a
failed attachment, and restore command history and an exit code across a
disconnect. They also check the shell's parent against the Rex server PID
and run vi with a second client attached.

For a manual check, run `echo "$REX_BLOCK $$"` in Portal. From a separate
terminal, use `rex capture -b BLOCK_ID --trim` and compare the output. Quit and
reopen Portal, then repeat the command to check that the shell PID survived.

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


## Distribution

The [local packaging instructions](RELEASE.md) produce a signed candidate and
matching source. The repository includes [AGPLv3](LICENSE) and the imported
terminal's [Apache 2.0 license](https://github.com/mxcl/stargate/blob/main/Terminal/TerminalHelpers/LICENSE). See
[provenance](https://github.com/mxcl/stargate/blob/main/Terminal/Sources/PortalTerminal/PROVENANCE.md) for the original revision.
Rex is distributed separately by Superlogical.
