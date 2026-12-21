#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source_app="$PWD/.build/beta/Portal.app"
target=/Applications/Portal.app
requirement='anchor apple generic and identifier "dev.mxcl.portal.terminal" and certificate leaf[subject.OU] = "ZU76A67LGU"'

verify_portal() {
  codesign --verify --strict --deep -R="$requirement" "$1" || return 1
  "$1/Contents/MacOS/PortalTerminalApp" --check
}

[[ ! -L "$target" ]] || { echo "Refusing to replace a symlink." >&2; exit 1; }
stage=$(mktemp -d /Applications/.portal-install.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
ditto "$source_app" "$stage/Portal.app"
verify_portal "$stage/Portal.app"

if [[ -e "$target" ]]; then
  codesign --verify --strict --deep -R="$requirement" "$target"
  code_hash() {
    codesign -dvvv "$1" 2>&1 | awk -F= '/^CDHash=/ {print $2}'
  }
  hash=$(code_hash "$target")
  if [[ -n "$hash" && "$hash" == "$(code_hash "$stage/Portal.app")" ]]; then
    echo "Installed Portal is current."
    exit 0
  fi
  backups="$HOME/Library/Application Support/RexPortal/Backups"
  mkdir -p "$backups"
  backup=$(mktemp -d "$backups/$(date +%Y%m%d-%H%M%S).XXXXXXXX")
  ditto -c -k --keepParent --sequesterRsrc "$target" "$backup/Portal.zip"
  ditto -x -k "$backup/Portal.zip" "$stage/restore"
  codesign --verify --strict --deep -R="$requirement" "$stage/restore/Portal.app"
  echo "Previous Portal saved to $backup/Portal.zip"
  # Exchange the two bundles on the same filesystem without a missing-app interval.
  swap_portal() {
    /usr/bin/swift -e 'import Darwin
      if renamex_np(CommandLine.arguments[1], CommandLine.arguments[2], UInt32(RENAME_SWAP)) != 0 {
          perror("Portal exchange"); exit(1)
      }' "$stage/Portal.app" "$target"
  }
  # Ask only the installed copy to quit so it can save its windows.
  /usr/bin/swift -e 'import AppKit
    let target = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "dev.mxcl.portal.terminal")
        .filter { $0.bundleURL?.standardizedFileURL == target }
    for app in apps { app.terminate() }
    let deadline = Date().addingTimeInterval(30)
    while apps.contains(where: { !$0.isTerminated }) {
        guard Date() < deadline else { print("Quit Portal and retry installation."); exit(1) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }' "$target"
  swap_portal
  if ! verify_portal "$target"; then
    swap_portal
    exit 1
  fi
else
  mv "$stage/Portal.app" "$target"
  verify_portal "$target"
fi
