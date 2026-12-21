#!/usr/bin/env bash
# Builds, signs, notarizes, and publishes a Ghostty Studio release.
# Usage: scripts/release.sh <x.y.z> [--dry-run]
#   --dry-run  bump nothing; build, notarize, staple, and sign the updater
#              archive for the current manifest version, then stop before any
#              commit, tag, push, GitHub release, or cask update.
#
# Publishes to GitHub Releases on $SOURCE_REPO (DMG for Homebrew and manual
# installs, a signed .app.tar.gz plus latest.json for the in-app updater) and
# bumps the cask in the tap at $TAP_DIR.
#
# Needs, on this Mac: a "Developer ID Application" identity in the keychain;
# the notarytool keychain profile $NOTARY_PROFILE; the updater private key as
# the generic password "ghostty-studio-updater-key" in the login keychain; gh
# logged in as $GH_USER; the tap cloned at $TAP_DIR.
set -euo pipefail

project_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$project_root"

SOURCE_REPO="${SOURCE_REPO:-taylorbird/ghostty-studio}"
TAP_REPO="${TAP_REPO:-taylorbird/homebrew-ghostty-studio}"
TAP_DIR="${TAP_DIR:-$project_root/../homebrew-ghostty-studio}"
GH_USER="${GH_USER:-taylorbird}"
NOTARY_PROFILE="${NOTARY_PROFILE:-notary}"
MACOS_SIGNING_IDENTITY="${MACOS_SIGNING_IDENTITY:-Developer ID Application}"
UPDATER_KEY_SERVICE="ghostty-studio-updater-key"

step() { printf '\033[36m==>\033[0m %s\n' "$*"; }
fail() { printf '\033[31mrelease:\033[0m %s\n' "$*" >&2; exit 1; }

version="${1:-}"
dry_run=0
[[ "${2:-}" == "--dry-run" ]] && dry_run=1
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "usage: scripts/release.sh <x.y.z> [--dry-run]"
tag="v$version"
cask="$TAP_DIR/Casks/ghostty-studio.rb"

# --- Preflight ---------------------------------------------------------------
step "Preflight"
xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 ||
  fail "notarytool profile '$NOTARY_PROFILE' missing; run 'xcrun notarytool store-credentials $NOTARY_PROFILE'"
security find-identity -v -p codesigning | grep -q -- "$MACOS_SIGNING_IDENTITY" ||
  fail "no codesigning identity matching '$MACOS_SIGNING_IDENTITY'"
security find-generic-password -s "$UPDATER_KEY_SERVICE" >/dev/null 2>&1 ||
  fail "updater key '$UPDATER_KEY_SERVICE' missing from the login keychain"
if ((!dry_run)); then
  [[ "$(git branch --show-current)" == main ]] || fail "release from main"
  [[ -z "$(git status --porcelain)" ]] || fail "working tree not clean"
  git rev-parse -q --verify "refs/tags/$tag" >/dev/null && fail "tag $tag already exists"
  GH_TOKEN="$(gh auth token --user "$GH_USER" 2>/dev/null)" || fail "gh has no token for $GH_USER"
  export GH_TOKEN
  [[ -f "$cask" ]] || fail "cask not found at $cask"
  [[ -z "$(git -C "$TAP_DIR" status --porcelain)" ]] || fail "tap working tree not clean"
  git -C "$TAP_DIR" pull -q --ff-only
  git pull -q --ff-only
fi

# --- Version -----------------------------------------------------------------
if ((!dry_run)); then
  step "Setting version $version"
  node --input-type=module -e '
    import { readFileSync, writeFileSync } from "node:fs";
    const v = process.argv[1];
    for (const file of ["package.json", "src-tauri/tauri.conf.json"]) {
      const text = readFileSync(file, "utf8");
      const next = text.replace(/^(  "version": )"[^"]*"/m, `$1"${v}"`);
      if (next === text && !text.includes(`"version": "${v}"`)) throw new Error(`no version in ${file}`);
      writeFileSync(file, next);
    }
  ' "$version"
  sed -i '' -E "1,/^version = /s/^version = \".*\"/version = \"$version\"/" src-tauri/Cargo.toml
  cargo update --manifest-path src-tauri/Cargo.toml --workspace --offline --quiet
  # Skip when a previous, failed run already committed this version.
  if ! git diff --quiet; then
    git commit -q -m "Release $tag" -- package.json src-tauri/tauri.conf.json src-tauri/Cargo.toml src-tauri/Cargo.lock
  fi
else
  version="$(node -p 'require("./package.json").version')"
  tag="v$version"
  step "Dry run for current version $version"
fi

# --- Build, sign, notarize, staple --------------------------------------------
step "Building, signing, and notarizing (a few minutes)"
MACOS_SIGNING_IDENTITY="$MACOS_SIGNING_IDENTITY" NOTARY_PROFILE="$NOTARY_PROFILE" \
  bash scripts/package-macos-local.sh

bundle_dir="$project_root/src-tauri/target/release/bundle"
app_path="$bundle_dir/macos/Ghostty Studio.app"
built_dmg="$bundle_dir/dmg/Ghostty Studio_${version}_aarch64.dmg"
[[ -f "$built_dmg" ]] || fail "expected DMG not found: $built_dmg"

# The DMG's notarization ticket covers the app inside it; staple the app too
# so the updater archive passes Gatekeeper offline.
xcrun stapler staple "$app_path"
assess="$(spctl --assess --type execute --verbose=2 "$app_path" 2>&1 || true)"
printf '%s\n' "$assess"
[[ "$assess" == *"source=Notarized Developer ID"* ]] || fail "Gatekeeper does not accept the stapled app"

dist="$project_root/dist-release/$version"
rm -rf -- "$dist"
mkdir -p "$dist"
dmg="$dist/GhosttyStudio-$version-arm64.dmg"
archive="$dist/GhosttyStudio-$version-arm64.app.tar.gz"
cp -- "$built_dmg" "$dmg"
COPYFILE_DISABLE=1 tar -czf "$archive" -C "$bundle_dir/macos" "Ghostty Studio.app"

step "Signing updater archive"
TAURI_SIGNING_PRIVATE_KEY="$(security find-generic-password -s "$UPDATER_KEY_SERVICE" -w)" \
  TAURI_SIGNING_PRIVATE_KEY_PASSWORD="" \
  pnpm exec tauri signer sign --app-version "$version" "$archive" >/dev/null
[[ -f "$archive.sig" ]] || fail "updater signature was not produced"

download_base="https://github.com/$SOURCE_REPO/releases/download/$tag"
node --input-type=module -e '
  import { readFileSync, writeFileSync } from "node:fs";
  const [out, version, url, sigFile] = process.argv.slice(1);
  const manifest = {
    version,
    notes: `Ghostty Studio ${version}`,
    pub_date: new Date().toISOString().replace(/\.\d{3}Z$/, "Z"),
    platforms: {
      "darwin-aarch64": { signature: readFileSync(sigFile, "utf8").trim(), url },
    },
  };
  writeFileSync(out, JSON.stringify(manifest, null, 2) + "\n");
' "$dist/latest.json" "$version" "$download_base/$(basename -- "$archive")" "$archive.sig"

(cd "$dist" && shasum -a 256 -- *.dmg *.tar.gz latest.json >SHA256SUMS.txt)
dmg_sha="$(shasum -a 256 "$dmg" | awk '{print $1}')"
step "Built $dist"
cat "$dist/SHA256SUMS.txt"

((dry_run)) && { step "Dry run: stopping before tag, push, and publish"; exit 0; }

# --- Publish -------------------------------------------------------------------
step "Tagging and pushing source"
git tag -a "$tag" -m "Ghostty Studio $version"
git push -q --atomic origin main "$tag"

step "Creating GitHub release on $SOURCE_REPO"
gh release create "$tag" -R "$SOURCE_REPO" --verify-tag \
  --title "Ghostty Studio $version" \
  --notes "Install: \`brew install --cask ${TAP_REPO%%/*}/ghostty-studio/ghostty-studio\`. Existing installs update themselves." \
  "$dmg" "$archive" "$archive.sig" "$dist/latest.json" "$dist/SHA256SUMS.txt"

step "Updating cask"
sed -i '' -E -e "s/^( *version ).*/\1\"$version\"/" -e "s/^( *sha256 ).*/\1\"$dmg_sha\"/" "$cask"
git -C "$TAP_DIR" commit -q -m "ghostty-studio $version" -- Casks/ghostty-studio.rb
git -C "$TAP_DIR" push -q

step "Released $version. Homebrew: brew upgrade --cask ghostty-studio"
