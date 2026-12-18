# Portal terminal import

Imported from mxcl/portal at `554e32c02ee79bd4b1cdc8ae44008bd6d966a5bd`.
The original terminal license is in `TerminalHelpers/LICENSE`.

Rex Portal retains the macOS renderer, command blocks, session catalog and
completion tools. Rex Server replaces the original session daemon and wire
protocol. One Rust helper handles completions, command history and Git status.
A second helper receives the Rex terminal data stream over a local Unix socket.
