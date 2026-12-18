#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PORTAL_SIGNING_IDENTITY="${PORTAL_SIGNING_IDENTITY:-Developer ID Application: Max Howell (ZU76A67LGU)}"
swift build --product PortalTerminalApp
bin=$(swift build --show-bin-path)
stage=$(mktemp -d "$PWD/.build/stage.XXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/Rex Portal.app"
contents="$app/Contents"
resources="$contents/Resources"
mkdir -p "$contents/MacOS" "$resources"
cp app/TerminalInfo.plist "$contents/Info.plist"
cp "$bin/PortalTerminalApp" "$contents/MacOS/"
cp -R "$bin/RexPortal_PortalTerminal.bundle" app/session-icon.png "$resources/"
cargo build --release --locked --manifest-path TerminalHelpers/Cargo.toml
mkdir -p "$contents/Helpers"
cp TerminalHelpers/target/release/{portal-completions,portal-rex-stream} "$contents/Helpers/"
scripts/bundle-terminal-completions.sh "$resources"
xcrun actool app/terminal/AppIcon.icon --compile "$resources" --platform macosx \
  --target-device mac --minimum-deployment-target 26.0 --app-icon AppIcon \
  --include-all-app-icons --enable-on-demand-resources NO \
  --output-partial-info-plist "$stage/icon.plist"
for bundle in "$contents/Helpers/"* "$app"; do
  codesign --force --sign "$PORTAL_SIGNING_IDENTITY" --options runtime --timestamp=none "$bundle"
done
codesign --verify --strict --deep "$app"
rm -rf ".build/Rex Portal.app"
mv "$app" .build/
echo "$PWD/.build/Rex Portal.app"
