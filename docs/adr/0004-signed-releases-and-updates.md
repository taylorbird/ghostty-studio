# ADR 0004: Developer ID releases with a Rust-only signed updater

- Status: accepted
- Date: 2026-12-21

## Decision

Releases are built and signed on the maintainer's Mac by `scripts/release.sh`: the app and DMG are
Developer ID signed with hardened runtime, notarized, and stapled, then published to GitHub Releases
on `taylorbird/ghostty-studio`. A Homebrew cask in `taylorbird/homebrew-ghostty-studio` installs the
DMG.

The app updates itself through `tauri-plugin-updater`, driven only from Rust (`src-tauri/src/updates.rs`):

- The feed URL is pinned in `tauri.conf.json` and must be HTTPS.
- Archives are verified against the compiled-in Ed25519 public key, and `requireSignedVersion`
  rejects a feed that pairs a version number with an archive signed for another version.
- Every install is preceded by a native confirmation dialog; nothing installs silently.
- The WebView gets no updater permission and no update IPC. The capability file is unchanged.
- Debug builds never check.

The bundle identifier is `com.tbird.ghostty-studio`, separate from the upstream project's.

## Consequences

- The updater private key lives only in the maintainer's login keychain
  (`ghostty-studio-updater-key`) and must be backed up; losing it means existing installs can no
  longer be updated in place.
- Releases are Apple Silicon only, matching the existing packaging script.
- There is no automatic rollback. The plugin replaces the bundle only after the archive verifies, and
  every previous DMG stays attached to its GitHub release for manual reinstall.
- The release-candidate workflow is unchanged and still produces ad-hoc evidence only.
