#!/bin/bash
# Check that a built application is the one this release is meant to contain.
set -euo pipefail
cd "$(dirname "$0")/.."
app="${1:?usage: check-app.sh APP VERSION CHANNEL REPOSITORY}"
version="${2:?version required}"
channel="${3:?channel required}"
repository="${4:?repository required}"
public_key="$(sed -n 's/^UPDATE_PUBLIC_KEY = //p' Config/UpdateSigning.xcconfig)"
expect() {
  local actual
  actual="$(/usr/libexec/PlistBuddy -c "Print :$1" "$app/Contents/Info.plist")"
  if [[ -z "$2" || "$actual" != "$2" ]]; then
    echo "Unexpected $1 in the built application: '$actual' instead of '$2'." >&2
    exit 1
  fi
}
expect CFBundleIdentifier com.alldeploy.MarkdownViewer
expect CFBundleVersion "$version"
expect CFBundleShortVersionString "$version"
expect MDVBuildChannel "$channel"
expect MDVUpdateRepository "$repository"
# Installed copies trust this key. A build with another one could not be updated.
expect SUPublicEDKey "$public_key"
expect SUVerifyUpdateBeforeExtraction true
architectures=" $(lipo -archs "$app/Contents/MacOS/Markdown Viewer") "
if [[ "$architectures" != *' arm64 '* || "$architectures" != *' x86_64 '* ]]; then
  echo "The application is not universal:$architectures" >&2
  exit 1
fi
codesign --verify --deep --strict "$app"
