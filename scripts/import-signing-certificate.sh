#!/bin/bash
# Import the optional code-signing certificate on a GitHub Actions runner.
#
# Does nothing until Config/signing-certificate.sha1 is committed. From then on
# both secrets are required and must hold exactly that certificate.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ ! -f Config/signing-certificate.sha1 ]]; then
  echo 'No signing certificate is configured.'
  exit 0
fi
: "${MARKDOWN_VIEWER_SIGNING_P12_BASE64:?Set the MARKDOWN_VIEWER_SIGNING_P12_BASE64 secret}"
: "${MARKDOWN_VIEWER_SIGNING_P12_PASSWORD:?Set the MARKDOWN_VIEWER_SIGNING_P12_PASSWORD secret}"
: "${RUNNER_TEMP:?Run this on a GitHub Actions runner}"
: "${GITHUB_ENV:?Run this on a GitHub Actions runner}"
umask 077
keychain="$RUNNER_TEMP/markdown-viewer-signing.keychain-db"
p12="$RUNNER_TEMP/markdown-viewer-signing.p12"
keychain_password="$(openssl rand -hex 32)"
trap 'rm -f "$p12"' EXIT
printf '%s' "$MARKDOWN_VIEWER_SIGNING_P12_BASE64" | base64 --decode > "$p12"
security create-keychain -p "$keychain_password" "$keychain"
security set-keychain-settings -lut 3600 "$keychain"
security unlock-keychain -p "$keychain_password" "$keychain"
# Not extractable, and usable by codesign only.
security import "$p12" -k "$keychain" -f pkcs12 -P "$MARKDOWN_VIEWER_SIGNING_P12_PASSWORD" -x -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple:,codesign: -s -k "$keychain_password" "$keychain" >/dev/null
# codesign finds the identity only in a keychain on the search list.
security list-keychains -d user | xargs security list-keychains -d user -s "$keychain"
expected="$(tr -d '[:space:]' < Config/signing-certificate.sha1)"
found="$(security find-identity -p codesigning "$keychain" | awk '$1 ~ /^[0-9]+\)$/ && length($2) == 40 { print $2 }' | sort -u)"
if [[ "$found" != "$expected" ]]; then
  echo 'The certificate in the secret is not the one in Config/signing-certificate.sha1.' >&2
  exit 1
fi
echo "SIGNING_KEYCHAIN=$keychain" >> "$GITHUB_ENV"
