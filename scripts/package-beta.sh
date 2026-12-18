#!/bin/bash
# Local only. No upload, notarization, tags, or changes to the working tree.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ -z "$(git status --porcelain)" ]] || { echo "Commit changes before building a source-matched candidate." >&2; exit 1; }
version=$(plutil -extract CFBundleShortVersionString raw app/TerminalInfo.plist)
revision=$(git rev-parse HEAD)
arch=$(uname -m)
name="Rex-Portal-$version-macos-$arch"
out="$PWD/.build/candidates/$revision"
mkdir -p "$out"
stage=$(mktemp -d "$out/build.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
git archive --format=tar.gz --prefix="rex-portal-$version/" "$revision" > "$stage/source.tar.gz"
tar -xzf "$stage/source.tar.gz" -C "$stage"
src="$stage/rex-portal-$version"
# Only reuse the pinned tarball. The build checks its digest before extraction.
mkdir -p "$src/.build/vendor/fig-autocomplete"
for file in .build/vendor/fig-autocomplete/*.tgz; do
  if [[ -f "$file" ]]; then cp "$file" "$src/.build/vendor/fig-autocomplete/"; fi
done
unset CARGO_TARGET_DIR REX_PORTAL_COMPLETIONS_DIR
cd "$src"
scripts/build.sh release
ditto -c -k --keepParent --sequesterRsrc ".build/beta/Rex Portal.app" "$stage/$name.zip"
ditto -x -k "$stage/$name.zip" "$stage/unpacked"
app="$stage/unpacked/Rex Portal.app"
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
cargo test --manifest-path TerminalHelpers/Cargo.toml --locked
REX_PORTAL_INTEGRATION=1 REX_PORTAL_TEST_APP="$app" swift test
uv run scripts/probe-rex-stream.py
cd "$out"
mv "$stage/source.tar.gz" "$name-source.tar.gz"
mv "$stage/$name.zip" .
shasum -a 256 "$name.zip" "$name-source.tar.gz" > SHA256SUMS
echo "Local pre-notarization candidate in $out"
