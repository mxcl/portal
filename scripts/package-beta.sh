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
[[ "$(git rev-parse "$revision:Terminal")" == "$terminal_tree" ]] || {
  echo "Terminal has changed. Review the shared package and update Terminal.tree before packaging." >&2
  exit 1
}
src="$stage/portal-$version"
git archive --prefix="portal-$version/" "$revision" | tar -xf - -C "$stage"
tar -czf "$stage/source.tar.gz" -C "$stage" "portal-$version"
cache=.build/vendor/fig-autocomplete
mkdir -p "$src/Terminal/$cache"
for file in Terminal/"$cache"/*.tgz; do
  if [[ -f "$file" ]]; then cp "$file" "$src/Terminal/$cache/"; fi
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
for item in AppUpdater-LICENSE.md Version-LICENSE \
  AppUpdater_AppUpdater.bundle/Contents/Resources/{trusted-root,tuf-root}.json \
  Portal-LICENSE Portal-Terminal-LICENSE Rust-Licenses.txt completions/fig/LICENSE \
  RexPortal_PortalTerminal.bundle/Contents/Resources/completions/command-descriptions.json; do
  test -s "$app/Contents/Resources/$item"
done
"$app/Contents/MacOS/PortalTerminalApp" --check
GIT_CONFIG_GLOBAL=/dev/null cargo test --manifest-path Terminal/TerminalHelpers/Cargo.toml --locked
REX_PORTAL_INTEGRATION=1 REX_PORTAL_TEST_APP="$app" swift test
REX_PORTAL_INTEGRATION=1 REX_PORTAL_TEST_APP="$app" swift test --package-path Terminal
uv run scripts/probe-rex-stream.py
scripts/package-dmg.sh "$app" "$stage"
cd "$out"
mv "$stage/source.tar.gz" "$name-source.tar.gz"
mv "$stage/$name.zip" "$stage/Portal-$version.dmg" .
shasum -a 256 "Portal-$version.dmg" "$name.zip" "$name-source.tar.gz" > SHA256SUMS
echo "Local pre-notarization candidate in $out"
