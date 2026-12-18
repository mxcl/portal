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
app and completion helper with the local Developer ID by default. Set
`PORTAL_SIGNING_IDENTITY=-` for an ad hoc local build.

## How it works

The app launches the bundled Rex CLI from Rex.app. A long-lived `rex do` Lua
script uses the Rex control protocol for terminal input, sizes, modes and VT
snapshots. The CLI handles server negotiation. The app targets only its own
saved Rex blocks. Reattachment never resubmits pending input or creates another
shell. Sessions created by older Portal daemons stay with those daemons.

Rex 1.0.1 does not implement `rex block stream`. Portal polls rendered screens,
so transient updates can be lost and long scrollbacks can be expensive. The shell
prints session-specific records for command boundaries, working directory and exit
status. Portal converts them to OSC 133 for its renderer. They are visible in
Rex's own scrollback and include base64-encoded command text. Treat the scrollback
and local session metadata as sensitive. This prototype supports local shells only.

## Verify

```sh
swift test
cargo test --locked --manifest-path TerminalHelpers/Cargo.toml
REX_PORTAL_INTEGRATION=1 swift test --filter RexTests
```

The integration test creates and removes a temporary Rex session. It checks the
shell's parent against the running Rex server PID, changes the terminal size,
disconnects during a command, checks output and exit status after reattachment,
and switches in and out of the alternate screen.

For a manual check, run `echo "$REX_BLOCK $$"` in Rex Portal. From a separate
terminal, use `rex capture -b BLOCK_ID --trim` and compare the output. Quit and
reopen Rex Portal, then repeat the command to check that the shell PID survived.

## Experimental terminal stream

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
general snapshots or handle backpressure. Before enabling streaming in the app,
test large transfers, long disconnects and cold starts. Keep a local record of
command boundaries for replay. Select the backend before shell initialization.
If a stream fails mid-command, never resend input or bootstrap a replacement shell.

The cold-start check also compares three fresh snapshots with identical visible
output, varying the OSC 133 command payload and exit code separately. Excluding
the per-connection resize APC, all three were byte-identical on the tested build.
Portal must retain those fields independently to reconstruct command blocks.

Protocol references for comparison include [RexPocket's terminal stream](https://github.com/leizhiyuan/rexpocket/blob/master/core/src/main/kotlin/me/leaver/rexpocket/core/TerminalStream.kt)
and [herdr-mcp's server identity checks](https://github.com/whshang/herdr-mcp/blob/main/crates/herdr-mcp/src/rex_terminal.rs).
The probe was implemented independently.
