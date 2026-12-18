#!/bin/sh
# --- irnbru
# secrets:
#   - keyring/apple-notarization/mxcl@me.com
# ---
set -eu

# Adapted from av/scripts/build-notarize-dmg.sh. Keep this script narrowly
# scoped to a Developer ID signed Portal build and Apple's notary service.
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
[ "$#" -eq 1 ] && [ "${1##*/}" = Portal.app ] && [ -d "$1" ] && [ ! -L "$1" ] || exit 64
app=$(cd "$1" && pwd -P)
/usr/bin/codesign --verify --strict --deep \
  -R='anchor apple generic and identifier "dev.mxcl.portal.terminal" and certificate leaf[subject.OU] = "ZU76A67LGU"' "$app"
stage=$(/usr/bin/mktemp -d /private/tmp/portal-notary.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
/usr/bin/ditto -c -k --keepParent --sequesterRsrc "$app" "$stage/Portal.zip"
APPLE_USERNAME=mxcl@me.com
APPLE_PASSWORD=$(/opt/bru/bin/keyring get apple-notarization "$APPLE_USERNAME")
/usr/bin/xcrun notarytool submit "$stage/Portal.zip" \
  --apple-id "$APPLE_USERNAME" --team-id ZU76A67LGU --password "$APPLE_PASSWORD" \
  --wait --output-format json > "$stage/result.json"
unset APPLE_PASSWORD
/bin/cat "$stage/result.json"
[ "$(/usr/bin/plutil -extract status raw "$stage/result.json")" = Accepted ]
/usr/bin/xcrun stapler staple "$app"
/usr/bin/xcrun stapler validate "$app"
