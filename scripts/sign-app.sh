#!/bin/bash
# Sign the application and Sparkle's helpers, innermost code first, with the
# certificate named in Config/signing-certificate.sha1.
#
# For Developer ID later: replace that certificate, replace --timestamp=none
# with --timestamp, add --options runtime for the application, and notarize.
set -euo pipefail
cd "$(dirname "$0")/.."
app="${1:?usage: sign-app.sh APP}"
identity="$(tr -d '[:space:]' < Config/signing-certificate.sha1)"
[[ "$identity" =~ ^[0-9A-F]{40}$ ]] || { echo 'Config/signing-certificate.sha1 must hold one SHA-1 fingerprint.' >&2; exit 1; }
sign() {
  codesign --force --sign "$identity" --timestamp=none --preserve-metadata=identifier,entitlements,flags \
    ${SIGNING_KEYCHAIN:+--keychain "$SIGNING_KEYCHAIN"} "$1"
}
framework="$app/Contents/Frameworks/Sparkle.framework"
for helper in "$framework"/Versions/B/XPCServices/*.xpc "$framework/Versions/B/Updater.app" \
              "$framework/Versions/B/Autoupdate" "$framework" "$app"; do
  sign "$helper"
done
codesign --verify --deep --strict "$app"
# The requirement ties later versions to this certificate, so macOS keeps the
# folder permissions people gave the application when it is updated.
codesign --verify --strict -R="identifier \"com.alldeploy.MarkdownViewer\" and certificate leaf = H\"$identity\"" "$app"
