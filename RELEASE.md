# Preparing Rex Portal for direct macOS distribution

## Local candidate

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

## Before public distribution

- Confirm the upstream import, icon, completion data and included license notices
  are appropriate for the release. Preserve the corresponding source archive.
- For a new Rex version, use an isolated test machine. Review server identity,
  CLI signature and protocol changes before changing both exact build checks
  in `RexStream.swift` and `probe-rex-stream.py`. Rerun the full candidate build.
- After approval for external submission, submit the candidate ZIP to Apple with
  `xcrun notarytool submit` using a configured keychain profile and wait for
  acceptance. Inspect the submission log. Extract the original ZIP, staple the
  ticket to the app with `xcrun stapler staple`, then run `xcrun stapler validate`
  and `spctl --assess --type execute --verbose=4` on the app.
- Repackage the stapled app with `ditto -c -k --keepParent --sequesterRsrc`.
  Recompute SHA-256 for the final ZIP. Verify the extracted copy again.
- Test a quarantined copy on a clean Apple silicon Mac without developer tools,
  including macOS 26. Check missing Rex, incompatible Rex, a successful launch,
  Finder folder opening, commands, vi, reconnect, quit and restore, and both
  history controls. Test upgrading a previous build with an idle session.
  Never use a personal terminal history for a destructive test.
- Only distribute after an explicit release decision.
