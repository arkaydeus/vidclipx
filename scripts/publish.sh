#!/usr/bin/env bash
# Publishes the release built by `mise run release` to GitHub Releases (see docs/RELEASING.md).
# Verifies tag v<version> points to the packaged commit and uploads the dmg, zip and appcast.
# Sparkle's feed URL (releases/latest/download/appcast.xml) follows the newest release, so
# this must be a full (not draft, not prerelease) release.
#
# Never run by `mise run release` or CI. Set YES=1 to skip the confirmation prompt.
set -euo pipefail

cd "$(dirname "$0")/.."

source scripts/release-common.sh

lock_release
COMMIT="$(clean_commit)"

VERSION="$(awk -F'"' '/^ *MARKETING_VERSION:/ { print $2; exit }' project.yml)"
BUILD="$(awk -F'"' '/^ *CURRENT_PROJECT_VERSION:/ { print $2; exit }' project.yml)"
TAG="v$VERSION"
DMG="$OUT/VidClipX-$VERSION.dmg"
ZIP="$OUT/VidClipX-$VERSION.zip"
APPCAST="$OUT/appcast.xml"

[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$BUILD" =~ ^[0-9]+$ ]] ||
    fail "invalid version or build in project.yml"
[[ -f "$OUT/manifest.txt" ]] || fail "no verified release manifest; run 'mise run release' first"
expected_manifest="$(release_manifest "$OUT" "$COMMIT" "$VERSION" "$BUILD")" ||
    fail "could not read all verified release assets"
[[ "$(cat "$OUT/manifest.txt")" == "$expected_manifest" ]] ||
    fail "release assets do not match this commit, version, build or manifest; rerun 'mise run release'"
xcrun stapler validate "$DMG" >/dev/null || fail "$DMG is not stapled"

command -v gh >/dev/null || fail "GitHub CLI (gh) not found"
gh auth status --hostname github.com >/dev/null 2>&1 || fail "run 'mise exec -- gh auth login' first"

# Fetch fresh main from the repository that will receive the assets.
REMOTE="$REPO_URL.git"
git fetch --quiet --no-tags "$REMOTE" refs/heads/main
git merge-base --is-ancestor "$COMMIT" FETCH_HEAD ||
    fail "commit $COMMIT is not reachable from main on $REPO"

TAG_REF="refs/tags/$TAG"
remote_tag_commit() {
    local refs status
    if refs="$(git ls-remote --exit-code "$REMOTE" "$TAG_REF" "$TAG_REF^{}")"; then
        # Annotated tags report both the tag object and its peeled target.
        awk -v tag="$TAG_REF" '$2 == tag { direct = $1 }
            $2 == tag "^{}" { peeled = $1 }
            END { print (peeled ? peeled : direct) }' <<<"$refs"
    else
        status=$?
        [[ "$status" == 2 ]] || return "$status"
    fi
}

tag_commit="$(remote_tag_commit)" || fail "could not verify remote tag $TAG"
[[ -z "$tag_commit" || "$tag_commit" == "$COMMIT" ]] ||
    fail "remote tag $TAG points to $tag_commit, expected $COMMIT"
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

# A normal push refuses to replace a tag created in the meantime.
[[ "$(clean_commit)" == "$COMMIT" ]] || fail "checkout changed during publish confirmation"
if [[ -z "$tag_commit" ]]; then
    git push "$REMOTE" "$COMMIT:$TAG_REF"
fi
[[ "$(remote_tag_commit)" == "$COMMIT" ]] || fail "remote tag $TAG does not match $COMMIT"

gh release create "$TAG" --repo "$REPO" --verify-tag --latest --title "VidClipX $VERSION" \
    "${NOTES_ARGS[@]}" "$DMG" "$ZIP" "$APPCAST"

echo "Published $TAG. Feed: $REPO_URL/releases/latest/download/appcast.xml"
