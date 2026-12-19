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
source archive with the matching binary. The ZIP is **pre-notarization**.

## Notarize and install locally

Portal uses `dev.mxcl.portal.terminal`. Stargate uses `dev.mxcl.stargate`.
The Rex-backed app keeps its data in `~/Library/Application Support/RexPortal`.
On first launch it imports saved Rex windows and the completion preference
from the former Rex Portal beta. It leaves legacy shell sessions alone.

The notarization path is for the maintainer's Developer ID team. After reviewing
the helper, bless it with `/opt/bru/bin/bru bless scripts/build-notarize-app.sh`.
A change to that helper requires a new blessing. Run one of these commands.

- `scripts/build.sh --notarize` builds a release, submits a temporary ZIP to
  Apple through IrnBru, waits for acceptance and staples the app in `.build/beta`.
- `scripts/build.sh --install` also saves a verified copy of the installed Portal
  under `~/Library/Application Support/RexPortal/Backups` and replaces
  `/Applications/Portal.app`. Quit the installed app first.
- `scripts/install-notarized.sh` retries installation of an already stapled
  build without a second submission.

To notarize an existing candidate, unpack its ZIP and use
`/opt/bru/bin/bru run "$PWD/scripts/build-notarize-app.sh" "/absolute/path/to/Portal.app"`.
None of these commands publishes a release.

## Before public distribution

- Confirm the upstream import, icon, completion data and included license notices
  are appropriate for the release. Preserve the corresponding source archive.
- For a new Rex version, use an isolated test machine. Review server identity,
  CLI signature and protocol changes before changing both exact build checks
  in `RexStream.swift` and `probe-rex-stream.py`. Rerun the full candidate build.
- After approval for external submission, notarize the exact candidate using the
  helper above. Run `spctl --assess --type execute --verbose=4` on the stapled app.
- Repackage the stapled app with `ditto -c -k --keepParent --sequesterRsrc`.
  Recompute SHA-256 for the final ZIP. Verify the extracted copy again.
- Test a quarantined copy on a clean Apple silicon Mac without developer tools,
  including macOS 26. Check missing Rex, incompatible Rex, a successful launch,
  Finder folder opening, commands, vi, reconnect, quit and restore, and both
  history controls. Test upgrading a previous build with an idle session.
  Never use a personal terminal history for a destructive test.
- Only distribute after an explicit release decision.
