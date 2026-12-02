#!/usr/bin/env bash
# Builds a distributable VidClipX release (see docs/RELEASING.md):
#
#   1. archives the Release configuration and exports it with the Developer ID certificate
#      (hardened runtime, secure timestamp, embedded Sparkle framework and XPC services re-signed);
#   2. notarizes and staples VidClipX.app;
#   3. packs the stapled app into the Sparkle update zip and a signed, notarized, stapled .dmg;
#   4. writes an EdDSA-signed appcast.xml for the update zip;
#   5. checks everything with codesign, spctl and stapler.
#
# Outputs go to build/release/: VidClipX-<version>.dmg, VidClipX-<version>.zip, appcast.xml.
# Nothing is uploaded; `make publish` does that.
#
# Needs the "Developer ID Application" certificate and the `orkestrator-notary` notarytool
# keychain profile in the login keychain, and Sparkle's EdDSA private key (generate_keys).
set -euo pipefail

cd "$(dirname "$0")/.."

NOTARY_PROFILE="${NOTARY_PROFILE:-orkestrator-notary}"
DERIVED="build/DerivedData"
OUT="build/release"
WORK="$OUT/work"
SPARKLE_BIN="$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/bin"
REPO_URL="https://github.com/arkaydeus/vidclipx"

log() { printf '\n==> %s\n' "$*"; }
fail() { printf 'error: %s\n' "$*" >&2; exit 1; }

setting() {
    # Reads a resolved build setting of the VidClipX target in the Release configuration.
    printf '%s\n' "$BUILD_SETTINGS" | awk -v key="$1" '$1 == key { sub(/^[^=]*= /, ""); print; exit }'
}

notarize() {
    local file="$1" output id status
    log "Notarizing $(basename "$file") (profile $NOTARY_PROFILE)"
    output="$(xcrun notarytool submit "$file" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json)" ||
        fail "notarytool submit failed: $output"
    id="$(plutil -extract id raw -o - - <<<"$output")"
    status="$(plutil -extract status raw -o - - <<<"$output")"
    echo "Submission $id: $status"
    echo "$(basename "$file") $id $status" >> "$OUT/notarization.txt"
    if [[ "$status" != "Accepted" ]]; then
        xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" || true
        fail "notarization of $(basename "$file") was $status"
    fi
}

# --- Preflight --------------------------------------------------------------------------

security find-identity -v -p codesigning | grep -q "Developer ID Application" ||
    fail "no Developer ID Application certificate in the keychain (Debug builds don't need one)"
xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 ||
    fail "notarytool profile '$NOTARY_PROFILE' is missing or rejected; see docs/RELEASING.md"

rm -rf "$OUT"
mkdir -p "$WORK"

mise exec -- xcodegen generate >/dev/null

BUILD_SETTINGS="$(xcodebuild -project VidClipX.xcodeproj -target VidClipX -configuration Release \
    -showBuildSettings 2>/dev/null)"
VERSION="$(setting MARKETING_VERSION)"
BUILD="$(setting CURRENT_PROJECT_VERSION)"
TEAM_ID="$(setting DEVELOPMENT_TEAM)"
FEED_URL="$(setting SPARKLE_FEED_URL)"
PUBLIC_KEY="$(setting SPARKLE_PUBLIC_ED_KEY)"
[[ -n "$VERSION" && -n "$BUILD" && -n "$TEAM_ID" ]] || fail "could not read version or team from project.yml"
log "VidClipX $VERSION ($BUILD), team $TEAM_ID"

# --- Archive and export -----------------------------------------------------------------

log "Archiving (Release)"
xcodebuild -project VidClipX.xcodeproj -scheme VidClipX -configuration Release \
    -derivedDataPath "$DERIVED" -destination 'generic/platform=macOS' \
    -archivePath "$WORK/VidClipX.xcarchive" -quiet archive

[[ -x "$SPARKLE_BIN/generate_appcast" ]] || fail "Sparkle tools not found in $SPARKLE_BIN"
if [[ "$("$SPARKLE_BIN/generate_keys" -p 2>/dev/null)" != "$PUBLIC_KEY" ]]; then
    fail "SPARKLE_PUBLIC_ED_KEY in project.yml does not match the keychain key (generate_keys -p)"
fi

cat > "$WORK/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>developer-id</string>
    <key>signingStyle</key><string>manual</string>
    <key>signingCertificate</key><string>Developer ID Application</string>
    <key>teamID</key><string>$TEAM_ID</string>
</dict>
</plist>
PLIST

log "Exporting with Developer ID"
xcodebuild -exportArchive -archivePath "$WORK/VidClipX.xcarchive" \
    -exportOptionsPlist "$WORK/ExportOptions.plist" -exportPath "$WORK/export" -quiet
APP="$WORK/export/VidClipX.app"
[[ -d "$APP" ]] || fail "export did not produce VidClipX.app"

log "Verifying signatures"
codesign --verify --deep --strict --verbose=2 "$APP"
# Every nested piece of code must carry our Developer ID, the hardened runtime and a timestamp.
while IFS= read -r code; do
    info="$(codesign -dvv "$code" 2>&1)"
    grep -q "TeamIdentifier=$TEAM_ID" <<<"$info" || fail "$code is not signed by team $TEAM_ID"
    grep -q "Timestamp=" <<<"$info" || fail "$code has no secure timestamp"
    grep -Eq "flags=.*runtime" <<<"$info" || fail "$code does not use the hardened runtime"
    echo "ok: ${code#"$WORK/export/"}"
done < <(
    echo "$APP"
    find "$APP/Contents" ! -type l \( -name "*.framework" -o -name "*.xpc" -o -name "*.app" -o -name "*.dylib" \) -print
    find "$APP/Contents/Frameworks" -type f -name Autoupdate -print
)

# --- Notarize the app -------------------------------------------------------------------

: > "$OUT/notarization.txt"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$WORK/VidClipX-notarize.zip"
notarize "$WORK/VidClipX-notarize.zip"
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"

# --- Update zip and dmg -----------------------------------------------------------------

ZIP="$OUT/VidClipX-$VERSION.zip"
DMG="$OUT/VidClipX-$VERSION.dmg"

log "Creating update zip"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

log "Creating dmg"
STAGE="$WORK/dmg"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/VidClipX.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "VidClipX $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO \
    -imagekey zlib-level=9 -ov "$DMG" >/dev/null
SIGN_ID="$(security find-identity -v -p codesigning | awk -v team="($TEAM_ID)\"" \
    '/Developer ID Application/ && index($0, team) { print $2; exit }')"
[[ -n "$SIGN_ID" ]] || fail "no Developer ID Application certificate for team $TEAM_ID"
codesign --force --timestamp --sign "$SIGN_ID" "$DMG"
notarize "$DMG"
xcrun stapler staple "$DMG"

# --- Appcast ----------------------------------------------------------------------------

log "Generating signed appcast"
UPDATES="$WORK/updates"
mkdir -p "$UPDATES"
cp "$ZIP" "$UPDATES/"
# Optional release notes: docs/release-notes/<version>.html is embedded in the appcast item.
NOTES_ARGS=()
if [[ -f "docs/release-notes/$VERSION.html" ]]; then
    cp "docs/release-notes/$VERSION.html" "$UPDATES/VidClipX-$VERSION.html"
    NOTES_ARGS=(--embed-release-notes)
fi
# Keep earlier releases' items: start from the currently published appcast, if any.
curl -fsSL "$FEED_URL" -o "$UPDATES/appcast.xml" 2>/dev/null || rm -f "$UPDATES/appcast.xml"
"$SPARKLE_BIN/generate_appcast" \
    --download-url-prefix "$REPO_URL/releases/download/v$VERSION/" \
    --link "$REPO_URL" --maximum-deltas 0 ${NOTES_ARGS[@]+"${NOTES_ARGS[@]}"} \
    -o "$OUT/appcast.xml" "$UPDATES"
grep -q "sparkle:edSignature" "$OUT/appcast.xml" || fail "appcast.xml has no EdDSA signature"

# --- Final checks -----------------------------------------------------------------------

log "Gatekeeper and stapler checks"
spctl -a -vv "$APP"
spctl -a -vv -t open --context context:primary-signature "$DMG"
xcrun stapler validate "$APP"
xcrun stapler validate "$DMG"

# Check the app as a user receives it, from inside the dmg.
MOUNT="$(mktemp -d)"
hdiutil attach -nobrowse -readonly -mountpoint "$MOUNT" "$DMG" >/dev/null
trap 'hdiutil detach "$MOUNT" -quiet >/dev/null 2>&1 || true' EXIT
spctl -a -vv "$MOUNT/VidClipX.app"
xcrun stapler validate "$MOUNT/VidClipX.app"
hdiutil detach "$MOUNT" -quiet
trap - EXIT

log "Release $VERSION ($BUILD) ready in $OUT"
ls -lh "$DMG" "$ZIP" "$OUT/appcast.xml"
cat "$OUT/notarization.txt"
echo "Publish with: make publish   (see docs/RELEASING.md)"
