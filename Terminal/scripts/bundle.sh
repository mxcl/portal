#!/bin/bash
set -euo pipefail
contents=${1:?absolute app Contents path required}
bin=${2:?absolute Swift build directory required}
cd "$(dirname "$0")/.."
resources="$contents/Resources"
mkdir -p "$resources" "$contents/Helpers"
cp -R "$bin/RexPortal_PortalTerminal.bundle" app/session-icon.png "$resources/"
cargo build --release --locked --manifest-path TerminalHelpers/Cargo.toml
cp TerminalHelpers/target/release/{portal-completions,portal-rex-stream} "$contents/Helpers/"
scripts/fetch-terminal-completions.sh >/dev/null
scripts/bundle-terminal-completions.sh "$resources"
cp LICENSE "$resources/Portal-LICENSE"
cp Sources/PortalTerminal/PROVENANCE.md "$resources/"
python3 scripts/bundle-notices.py "$resources/Rust-Licenses.txt"
