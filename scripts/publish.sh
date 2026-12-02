#!/usr/bin/env bash
# Publishes the release built by `make release` to GitHub Releases (see docs/RELEASING.md).
# Creates tag v<version> on the current commit and uploads the dmg, update zip and appcast.xml.
# Sparkle's feed URL (releases/latest/download/appcast.xml) follows the newest release, so
# this must be a full (not draft, not prerelease) release.
#
# Never run by `make release` or CI. Set YES=1 to skip the confirmation prompt.
set -euo pipefail

cd "$(dirname "$0")/.."

REPO="arkaydeus/vidclipx"
OUT="build/release"

fail() { printf 'error: %s\n' "$*" >&2; exit 1; }

VERSION="$(awk -F'"' '/^ *MARKETING_VERSION:/ { print $2; exit }' project.yml)"
BUILD="$(awk -F'"' '/^ *CURRENT_PROJECT_VERSION:/ { print $2; exit }' project.yml)"
TAG="v$VERSION"
DMG="$OUT/VidClipX-$VERSION.dmg"
ZIP="$OUT/VidClipX-$VERSION.zip"
APPCAST="$OUT/appcast.xml"

for file in "$DMG" "$ZIP" "$APPCAST"; do
    [[ -f "$file" ]] || fail "$file not found; run 'make release' first"
done
grep -q "sparkle:version=\"$BUILD\"\|<sparkle:version>$BUILD</sparkle:version>" "$APPCAST" ||
    fail "appcast.xml has no item for build $BUILD; rerun 'make release'"
xcrun stapler validate "$DMG" >/dev/null || fail "$DMG is not stapled"

command -v gh >/dev/null || fail "GitHub CLI (gh) not found"
gh auth status >/dev/null 2>&1 || fail "run 'gh auth login' first"
[[ -z "$(git status --porcelain)" ]] || fail "working tree is not clean; commit the version bump first"
COMMIT="$(git rev-parse HEAD)"
git fetch --quiet origin
[[ -n "$(git branch -r --contains "$COMMIT")" ]] || fail "commit $COMMIT is not pushed to origin"
if gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
    fail "release $TAG already exists"
fi

echo "About to publish VidClipX $VERSION ($BUILD) as $TAG on $REPO at $COMMIT:"
printf '  %s\n' "$DMG" "$ZIP" "$APPCAST"
if [[ "${YES:-}" != "1" ]]; then
    read -r -p "Publish? [y/N] " answer
    [[ "$answer" == [yY]* ]] || fail "cancelled"
fi

NOTES_ARGS=(--generate-notes)
if [[ -f "docs/release-notes/$VERSION.md" ]]; then
    NOTES_ARGS=(--notes-file "docs/release-notes/$VERSION.md")
fi

gh release create "$TAG" --repo "$REPO" --target "$COMMIT" --title "VidClipX $VERSION" \
    "${NOTES_ARGS[@]}" "$DMG" "$ZIP" "$APPCAST"

echo "Published $TAG. Feed: https://github.com/$REPO/releases/latest/download/appcast.xml"
