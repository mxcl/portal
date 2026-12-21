#!/bin/bash
# Package the exact signed app supplied by the release workflow.
set -euo pipefail
app=${1:?Expected path to Portal.app}
out=${2:?Expected output directory}
[[ "${app##*/}" == Portal.app && -d "$app" && ! -L "$app" ]] || exit 64
codesign --verify --strict --deep -R='anchor apple generic and identifier "dev.mxcl.portal.terminal" and certificate leaf[subject.OU] = "ZU76A67LGU"' "$app"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
mkdir -p "$out"
stage=$(mktemp -d "$out/.dmg.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/image"
ditto "$app" "$stage/image/Portal.app"
hdiutil create -quiet -format UDZO -fs HFS+ -volname Portal -srcfolder "$stage/image" "$stage/Portal.dmg"
hdiutil verify -quiet "$stage/Portal.dmg"
mv "$stage/Portal.dmg" "$out/Portal-$version.dmg"
echo "$out/Portal-$version.dmg"
