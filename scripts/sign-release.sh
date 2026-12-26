#!/bin/bash
# Turn the archive from build-release.sh into publishable release files: the
# signed archive, its SHA-256 file, the Sparkle feed and the release notes.
#
# SPARKLE_PRIVATE_KEY signs the update. Code signing stays ad hoc unless
# Config/signing-certificate.sha1 exists; then import-signing-certificate.sh
# must have provided that certificate. This script runs no build code.
set -euo pipefail
cd "$(dirname "$0")/.."
channel="${1:?usage: sign-release.sh development|stable build-number}"
number="${2:?build number required}"
: "${SPARKLE_PRIVATE_KEY:?SPARKLE_PRIVATE_KEY is required to sign an update}"
sparkle_key="$SPARKLE_PRIVATE_KEY"
# Keep the key out of the environment of every program started below.
unset SPARKLE_PRIVATE_KEY
repository="${GITHUB_REPOSITORY:-sw-aka/markdown-viewer}"
release=build/release
metadata=(python3 scripts/release-metadata.py --series "$(tr -d '\n' < RELEASE_SERIES)" --number "$number"
          --channel "$channel" --repository "$repository" --output "$release")
"${metadata[@]}"
version="$(python3 -c 'import json; print(json.load(open("build/release/release.json"))["version"])')"
name="$(python3 -c 'import json; print(json.load(open("build/release/release.json"))["archive"])')"
archive="$release/$name"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
python3 scripts/check-archive.py "$archive"
mkdir "$work/unpacked"
ditto -x -k "$archive" "$work/unpacked"
python3 scripts/check-archive.py "$archive" "$work/unpacked"
app="$work/unpacked/Markdown Viewer.app"
scripts/check-app.sh "$app" "$version" "$channel" "$repository"

if [[ -f Config/signing-certificate.sha1 ]]; then
  scripts/sign-app.sh "$app"
  rm "$archive"
  ditto -c -k --norsrc --noextattr --noqtn --keepParent "$app" "$archive"
else
  echo 'No signing certificate is configured: keeping the ad hoc signature.'
fi

scripts/bootstrap-sparkle.sh
printf '%s' "$sparkle_key" | build/dependencies/Sparkle-2.10.0/bin/sign_update --ed-key-file - -p "$archive" > "$work/signature.txt"
# A wrong secret must fail here rather than publish an update nobody can install.
# check-app.sh has matched this key with the one committed in Config.
public_key="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$app/Contents/Info.plist")"
swift scripts/verify-update.swift "$public_key" "$(cat "$work/signature.txt")" "$archive"
"${metadata[@]}" --signature-file "$work/signature.txt" --archive "$archive" \
  --minimum-system "$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$app/Contents/Info.plist")"
(cd "$release" && shasum -a 256 "$name" > "$name.sha256" && shasum -a 256 -c "$name.sha256")
python3 scripts/release-notes.py --release "$release"
