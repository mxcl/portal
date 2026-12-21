#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PORTAL_SIGNING_IDENTITY="${PORTAL_SIGNING_IDENTITY:-Developer ID Application: Max Howell (ZU76A67LGU)}"
install_app=false
run=false
force=false
configuration=debug
for arg in "$@"; do
  case "$arg" in
    debug|release) configuration=$arg ;;
    --install) install_app=true ;;
    --run) run=true ;;
    --force) force=true ;;
    *) echo "Usage: $0 [debug|release] [--install [--run]] [--force]" >&2; exit 64 ;;
  esac
done
if $run && ! $install_app; then echo '--run requires --install' >&2; exit 64; fi
if $install_app; then configuration=release; fi
case "$configuration" in
  debug) timestamp=--timestamp=none ;;
  release)
    [[ "$PORTAL_SIGNING_IDENTITY" == "Developer ID Application: "* ]] || { echo "Developer ID required" >&2; exit 1; }
    timestamp=--timestamp
    ;;
esac
mkdir -p .build
stage=$(mktemp -d "$PWD/.build/stage.XXXXXX")
trap 'rm -rf "$stage"' EXIT
scratch="$PWD/.build"
if $force; then scratch="$stage/swift"; fi
build=(swift build -c "$configuration" --scratch-path "$scratch")
"${build[@]}" --product PortalTerminalApp
bin=$("${build[@]}" --show-bin-path)
app="$stage/Portal.app"
contents="$app/Contents"
resources="$contents/Resources"
mkdir -p "$contents/MacOS" "$resources"
cp app/TerminalInfo.plist "$contents/Info.plist"
cp "$bin/PortalTerminalApp" "$contents/MacOS/"
ditto "$bin/AppUpdater_AppUpdater.bundle" "$resources/AppUpdater_AppUpdater.bundle"
cp "$scratch/checkouts/Version/LICENSE" "$resources/Version-LICENSE"
cp "$scratch/checkouts/AppUpdater/LICENSE.md" "$resources/AppUpdater-LICENSE.md"
Terminal/scripts/bundle.sh "$contents" "$bin"
xcrun actool "$PWD/app/terminal/AppIcon.icon" --compile "$resources" --platform macosx \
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

if $install_app; then
  scripts/install.sh
  if $run; then open /Applications/Portal.app; fi
fi
