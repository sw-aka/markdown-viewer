#!/bin/bash
# Build the universal release application and archive it. This step never sees a
# signing key; scripts/sign-release.sh turns the archive into a release.
set -euo pipefail
cd "$(dirname "$0")/.."
channel="${1:?usage: build-release.sh development|stable build-number}"
number="${2:?build number required}"
shift 2
repository="${GITHUB_REPOSITORY:-sw-aka/markdown-viewer}"
series="$(tr -d '\n' < RELEASE_SERIES)"
# Leftovers of an earlier version must never end up in this release.
rm -rf build/release
python3 scripts/release-metadata.py --series "$series" --number "$number" --channel "$channel" --repository "$repository" --output build/release
version="$(python3 -c 'import json; print(json.load(open("build/release/release.json"))["version"])')"
archive="$(python3 -c 'import json; print(json.load(open("build/release/release.json"))["archive"])')"
scripts/bootstrap-sparkle.sh
xcodebuild -project MarkdownViewer.xcodeproj -scheme MarkdownViewer \
  -configuration Release -derivedDataPath build/ReleaseData \
  MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$version" \
  UPDATE_REPOSITORY="$repository" UPDATE_CHANNEL="$channel" \
  ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO build "$@"
app='build/ReleaseData/Build/Products/Release/Markdown Viewer.app'
scripts/check-app.sh "$app" "$version" "$channel" "$repository"
ditto -c -k --norsrc --noextattr --noqtn --keepParent "$app" "build/release/$archive"
echo "Built build/release/$archive"
