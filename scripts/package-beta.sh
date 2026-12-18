#!/bin/bash
# Local only. No upload, notarization, tags, or changes to the working tree.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ -z "$(git status --porcelain)" ]] || { echo "Commit changes before building a source-matched candidate." >&2; exit 1; }
version=$(plutil -extract CFBundleShortVersionString raw app/TerminalInfo.plist)
revision=$(git rev-parse HEAD)
arch=$(uname -m)
name="Portal-$version-macos-$arch"
out="$PWD/.build/candidates/$revision"
mkdir -p "$out"
stage=$(mktemp -d "$out/build.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
terminal_tree=$(cat Terminal.tree)
[[ "$(git -C ../stargate rev-parse HEAD:Terminal)" == "$terminal_tree" ]] || {
  echo "Check out the matching Stargate terminal package before packaging." >&2
  exit 1
}
src="$stage/rex-portal-$version"
git archive --prefix="rex-portal-$version/" "$revision" | tar -xf - -C "$stage"
git -C ../stargate archive --prefix=stargate/Terminal/ "$terminal_tree" | tar -xf - -C "$stage"
tar -czf "$stage/source.tar.gz" -C "$stage" "rex-portal-$version" stargate/Terminal
cache=.build/vendor/fig-autocomplete
mkdir -p "$stage/stargate/Terminal/$cache"
for file in ../stargate/Terminal/"$cache"/*.tgz; do
  if [[ -f "$file" ]]; then cp "$file" "$stage/stargate/Terminal/$cache/"; fi
done
unset CARGO_TARGET_DIR REX_PORTAL_COMPLETIONS_DIR
cd "$src"
scripts/build.sh release
ditto -c -k --keepParent --sequesterRsrc ".build/beta/Portal.app" "$stage/$name.zip"
ditto -x -k "$stage/$name.zip" "$stage/unpacked"
app="$stage/unpacked/Portal.app"
codesign --verify --strict --deep "$app"
for item in "$app" "$app/Contents/Helpers/"*; do
  info=$(codesign -dv --verbose=4 "$item" 2>&1)
  grep -q '^Authority=Developer ID Application:' <<<"$info"
  grep -q '^Timestamp=' <<<"$info"
  grep -q 'flags=.*runtime' <<<"$info"
done
for item in "$app/Contents/MacOS/PortalTerminalApp" "$app/Contents/Helpers/"*; do
  lipo -verify_arch "$arch" "$item"
done
[[ "$("$app/Contents/Helpers/portal-completions" --version)" == "portal-completions $version" ]]
for item in Portal-LICENSE Portal-Terminal-LICENSE Rust-Licenses.txt completions/fig/LICENSE \
  RexPortal_PortalTerminal.bundle/Contents/Resources/completions/command-descriptions.json; do
  test -s "$app/Contents/Resources/$item"
done
"$app/Contents/MacOS/PortalTerminalApp" --check
cargo test --manifest-path ../stargate/Terminal/TerminalHelpers/Cargo.toml --locked
REX_PORTAL_INTEGRATION=1 REX_PORTAL_TEST_APP="$app" swift test
REX_PORTAL_INTEGRATION=1 REX_PORTAL_TEST_APP="$app" swift test --package-path ../stargate/Terminal
uv run scripts/probe-rex-stream.py
cd "$out"
mv "$stage/source.tar.gz" "$name-source.tar.gz"
mv "$stage/$name.zip" .
shasum -a 256 "$name.zip" "$name-source.tar.gz" > SHA256SUMS
echo "Local pre-notarization candidate in $out"
