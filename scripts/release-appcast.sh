#!/usr/bin/env bash
# Generate and verify a Sparkle appcast in the release staging directory.
set -euo pipefail

SPARKLE_BIN="$1"
FEED_URL="$2"
REPO_URL="$3"
VERSION="$4"
BUILD="$5"
ZIP="$6"
NOTES="$7"
APPCAST="$8"
PUBLIC_KEY="$9"
VERIFIER="$(dirname "$0")/verify-sparkle-signature.swift"

fail() { printf 'error: %s\n' "$*" >&2; exit 1; }

UPDATES="$(mktemp -d "${APPCAST%/*}/.updates.XXXXXXXX")"
trap 'rm -rf "$UPDATES"' EXIT
cp "$ZIP" "$UPDATES/"
NOTES_ARGS=()
if [[ -f "$NOTES" ]]; then
    cp "$NOTES" "$UPDATES/VidClipX-$VERSION.html"
    NOTES_ARGS=(--embed-release-notes)
fi

# Sparkle reads the existing feed from the exact path passed via -o.
http_status="$(curl -sSL --max-time 60 --output "$APPCAST" --write-out '%{http_code}' "$FEED_URL")" ||
    fail "could not download $FEED_URL"
case "$http_status" in
    200)
        swift "$VERIFIER" "$PUBLIC_KEY" "$APPCAST" ||
            fail "published appcast has an invalid signature or uses another signing key"
        ;;
    404)
        if [[ "$FEED_URL" == "$REPO_URL/releases/latest/download/appcast.xml" ]]; then
            # GitHub returns 404 for a missing asset even when a release already exists.
            latest_url="https://api.github.com/repos/${REPO_URL#https://github.com/}/releases/latest"
            latest_status="$(curl -sSL --max-time 60 --output /dev/null --write-out '%{http_code}' "$latest_url")" ||
                fail "could not confirm this is the first GitHub release"
            [[ "$latest_status" == 404 ]] ||
                fail "appcast missing; GitHub latest-release lookup returned HTTP $latest_status"
        fi
        rm -f "$APPCAST"
        ;;
    *) fail "appcast download returned HTTP $http_status for $FEED_URL" ;;
esac

PREFIX="$REPO_URL/releases/download/v$VERSION/"
"$SPARKLE_BIN/generate_appcast" --download-url-prefix "$PREFIX" --link "$REPO_URL" \
    --maximum-versions 0 --maximum-deltas 0 ${NOTES_ARGS[@]+"${NOTES_ARGS[@]}"} \
    -o "$APPCAST" "$UPDATES"

swift "$VERIFIER" "$PUBLIC_KEY" "$APPCAST" || fail "generated appcast signature is invalid"

# Select the exact build and URL before verifying the signature of the ZIP we will ship.
sparkle="namespace-uri()='http://www.andymatuschak.org/xml-namespaces/sparkle'"
build_key="local-name()='version' and $sparkle"
version_key="local-name()='shortVersionString' and $sparkle"
item="/rss/channel/item[*[$build_key]='$BUILD' and *[$version_key]='$VERSION']"
enclosure="$item/enclosure[@url='$PREFIX${ZIP##*/}']"
[[ "$(xmllint --nonet --xpath "count($item)" "$APPCAST")" == 1 &&
   "$(xmllint --nonet --xpath "count($enclosure)" "$APPCAST")" == 1 ]] ||
    fail "appcast must contain exactly one enclosure for $VERSION ($BUILD) at the expected URL"
signature="$(xmllint --nonet --xpath "string($enclosure/@*[local-name()='edSignature' and $sparkle])" "$APPCAST")"
length="$(xmllint --nonet --xpath "string($enclosure/@length)" "$APPCAST")"
[[ -n "$signature" && "$length" == "$(stat -f %z "$ZIP")" ]] ||
    fail "invalid enclosure signature or length for $VERSION ($BUILD)"
swift "$VERIFIER" "$PUBLIC_KEY" "$ZIP" "$signature" || fail "update ZIP signature is invalid"
