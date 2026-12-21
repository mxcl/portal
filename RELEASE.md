# Preparing Portal for direct macOS distribution

## Local candidate

The shared [Stargate](https://github.com/mxcl/stargate) terminal package is
snapshotted in `Terminal/`. After syncing changes from Stargate, review the
diff and update `Terminal.tree` with `git rev-parse HEAD:Terminal > Terminal.tree`
after committing the package. The release script checks that tree ID.

Start with a clean commit, a working Developer ID Application identity, Xcode,
Rust, Python 3, uv and the supported local Rex server. Override
`PORTAL_SIGNING_IDENTITY` to select another Developer ID Application certificate.
Run `scripts/package-beta.sh` from the repository. This does not publish or
submit the bundle. Signing contacts Apple's timestamp service.

The script exports the commit, builds optimized native binaries, verifies the
pinned Fig archive, collects licenses, and signs both helpers and the app with
the hardened runtime. It extracts the ZIP, verifies signatures and architecture,
runs the extracted app’s dependency check, and runs Swift, Rust, real Rex and
stream probe tests. Outputs are in `.build/candidates/<commit>/`. Keep the
source archive with the matching binary. The ZIP and DMG are **pre-notarization**.

## Install locally

Portal uses `dev.mxcl.portal.terminal`. Stargate uses `dev.mxcl.stargate`.
The Rex-backed app keeps its data in `~/Library/Application Support/RexPortal`.
On first launch it imports saved Rex windows and the completion preference
from the former Rex Portal beta. It leaves legacy shell sessions alone.

Run `scripts/build.sh --install --run` to build a signed release, install it
in `/Applications`, and open Portal. Omit `--run` to install without launching.
Use `--force` for a fresh Swift build. An unchanged installation stays running.
Before replacing a changed installation, the installer backs it up under
`~/Library/Application Support/RexPortal/Backups` and asks Portal to quit.
Local builds and installs skip notarization.

## Notarize a distribution candidate

The notarization helper is for the maintainer's Developer ID team. After reviewing
the helper, bless it with `/opt/bru/bin/bru bless scripts/build-notarize-app.sh`.
A change to that helper requires a new blessing. Unpack the candidate ZIP and run
`/opt/bru/bin/bru run "$PWD/scripts/build-notarize-app.sh" "/absolute/path/to/Portal.app"`.

## Before public distribution

- Confirm the upstream import, icon, completion data and included license notices
  are appropriate for the release. Preserve the corresponding source archive.
- For a new Rex version, use an isolated test machine. Review server identity,
  CLI signature and protocol changes before changing both exact build checks
  in `RexStream.swift` and `probe-rex-stream.py`. Rerun the full candidate build.
- After approval for external submission, notarize the exact candidate using the
  helper above. Run `spctl --assess --type execute --verbose=4` on the stapled app.
- Repackage the stapled app with `ditto -c -k --keepParent --sequesterRsrc`.
  Run `scripts/package-dmg.sh /absolute/path/to/Portal.app .build/distribution`
  on the same stapled app. This uses uvx to run dmgbuild. Mount the DMG and check
  that Finder shows Portal on the left and the Applications link on the right
  above the Night Pass ridge. Recompute SHA-256 for both files and verify both copies.
- Attach `Portal-<version>.dmg` to the matching `v<version>` GitHub release in
  `mxcl/portal`. The version must match `CFBundleShortVersionString`. Keep the
  ZIP for manual downloads. [AppUpdater](https://github.com/mxcl/AppUpdater)
  discovers the DMG and requires the same signing identity and bundle identifier.
  Mark prereleases on GitHub so stable installations skip them.
- Test a quarantined copy on a clean Apple silicon Mac without developer tools,
  including macOS 26. Check missing Rex, incompatible Rex, a successful launch,
  Finder folder opening, commands, vi, reconnect, quit and restore, and both
  history controls. Test upgrading a previous build with an idle session.
  Never use a personal terminal history for a destructive test.
- Only distribute after an explicit release decision.
