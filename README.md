# Rex Portal

A standalone macOS terminal extracted from Portal. The app opens local shells
with command blocks, completion, searchable history and native tabs. It uses
Portal’s PTY daemon for now. Rex integration is the next experiment.

## Run

On macOS 26 or later, with Xcode and Rust installed, run

```sh
./scripts/build.sh
open ".build/Rex Portal.app"
```

The first build downloads checksum-pinned Fig completion specs. The app and
helpers authenticate each other using Developer ID team ZU76A67LGU. Use the
signed bundle for interactive sessions. The build stays in this checkout.

State lives under `~/Library/Application Support/RexPortal/Terminal`.
Closing a used tab detaches the shell. Exit the session to terminate it.

## Check

```sh
swift test
cargo test --locked --manifest-path TerminalHelpers/Cargo.toml
python3 scripts/test-terminal-sessions.py ".build/Rex Portal.app"
```

The last check uses the signed helpers and an isolated socket. It verifies
detach, continued execution, history replay, reattachment and shell exit.
