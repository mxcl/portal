#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PORTAL_SIGNING_IDENTITY="${PORTAL_SIGNING_IDENTITY:-Developer ID Application: Max Howell (ZU76A67LGU)}"
mode=${1:-debug}
configuration=$mode
if [[ "$mode" == --notarize || "$mode" == --install ]]; then configuration=release; fi
case "$configuration" in
  debug) timestamp=--timestamp=none ;;
  release)
    [[ "$PORTAL_SIGNING_IDENTITY" == "Developer ID Application: "* ]] || { echo "Developer ID required" >&2; exit 1; }
    timestamp=--timestamp
    ;;
  *) echo "usage: $0 [debug|release|--notarize|--install]" >&2; exit 2 ;;
esac
swift build -c "$configuration" --product PortalTerminalApp
bin=$(swift build -c "$configuration" --show-bin-path)
stage=$(mktemp -d "$PWD/.build/stage.XXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/Portal.app"
contents="$app/Contents"
resources="$contents/Resources"
mkdir -p "$contents/MacOS" "$resources"
cp app/TerminalInfo.plist "$contents/Info.plist"
cp "$bin/PortalTerminalApp" "$contents/MacOS/"
cp -R "$bin/RexPortal_PortalTerminal.bundle" app/session-icon.png "$resources/"
cargo build --release --locked --manifest-path TerminalHelpers/Cargo.toml
mkdir -p "$contents/Helpers"
cp TerminalHelpers/target/release/{portal-completions,portal-rex-stream} "$contents/Helpers/"
if [[ "$configuration" == release ]]; then
  scripts/fetch-terminal-completions.sh >/dev/null
fi
scripts/bundle-terminal-completions.sh "$resources"
cp LICENSE "$resources/Portal-LICENSE"
cp Sources/PortalTerminal/PROVENANCE.md "$resources/"
python3 scripts/bundle-notices.py "$resources/Rust-Licenses.txt"
xcrun actool app/terminal/AppIcon.icon --compile "$resources" --platform macosx \
  --target-device mac --minimum-deployment-target 26.0 --app-icon AppIcon \
  --include-all-app-icons --enable-on-demand-resources NO \
  --output-partial-info-plist "$stage/icon.plist"
for bundle in "$contents/Helpers/"* "$app"; do
  codesign --force --sign "$PORTAL_SIGNING_IDENTITY" --options runtime "$timestamp" "$bundle"
done
codesign --verify --strict --deep "$app"
output="$PWD/.build"
if [[ "$configuration" == release ]]; then output="$output/beta"; fi
mkdir -p "$output"
rm -rf "$output/Portal.app"
mv "$app" "$output/"
echo "$output/Portal.app"

if [[ "$mode" == --notarize || "$mode" == --install ]]; then
  /opt/bru/bin/bru run "$PWD/scripts/build-notarize-app.sh" "$output/Portal.app"
fi
if [[ "$mode" == --install ]]; then
  scripts/install-notarized.sh
fi
