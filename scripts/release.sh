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
# Verified outputs and their source manifest go to build/release/.
# Nothing is uploaded; `mise run publish` does that.
#
# Needs the "Developer ID Application" certificate and the `orkestrator-notary` notarytool
# keychain profile in the login keychain, and Sparkle's EdDSA private key (generate_keys).
set -euo pipefail

cd "$(dirname "$0")/.."

source scripts/release-common.sh

# XcodeGen comes from the version pinned in mise.toml; `mise run release` puts it on PATH.
command -v xcodegen >/dev/null || fail "XcodeGen not found; run 'mise run release'"

NOTARY_PROFILE="${NOTARY_PROFILE:-orkestrator-notary}"

log() { printf '\n==> %s\n' "$*"; }

setting() {
    # Reads a resolved build setting of the VidClipX target in the Release configuration.
    printf '%s\n' "$BUILD_SETTINGS" | awk -v key="$1" '$1 == key && !found { sub(/^[^=]*= /, ""); print; found = 1 }'
}

notarize() {
    local file="$1" output id status
    log "Notarizing $(basename "$file") (profile $NOTARY_PROFILE)"
    output="$(xcrun notarytool submit "$file" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json)" ||
        fail "notarytool submit failed: $output"
    id="$(plutil -extract id raw -o - - <<<"$output")"
    status="$(plutil -extract status raw -o - - <<<"$output")"
    echo "Submission $id: $status"
    echo "$(basename "$file") $id $status" >> "$ARTIFACTS/notarization.txt"
    if [[ "$status" != "Accepted" ]]; then
        xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" || true
        fail "notarization of $(basename "$file") was $status"
    fi
}

# --- Preflight --------------------------------------------------------------------------

lock_release
COMMIT="$(clean_commit)"

security find-identity -v -p codesigning | grep -q "Developer ID Application" ||
    fail "no Developer ID Application certificate in the keychain (Debug builds don't need one)"
xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 ||
    fail "notarytool profile '$NOTARY_PROFILE' is missing or rejected; see docs/RELEASING.md"

RELEASE_STAGE="$(mktemp -d build/.release-stage.XXXXXXXX)"
STAGING_ROOT="$PWD/$RELEASE_STAGE"
SOURCE="$STAGING_ROOT/source"
ARTIFACTS="$STAGING_ROOT/artifacts"
WORK="$STAGING_ROOT/work"
DERIVED="$STAGING_ROOT/DerivedData"
SPARKLE_BIN="$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/bin"
mkdir -p "$SOURCE" "$ARTIFACTS" "$WORK"
git archive "$COMMIT" | tar -xf - -C "$SOURCE"

(cd "$SOURCE" && xcodegen generate >/dev/null)
PROJECT="$SOURCE/VidClipX.xcodeproj"
BUILD_SETTINGS="$(xcodebuild -project "$PROJECT" -target VidClipX -configuration Release \
    -showBuildSettings)"
VERSION="$(setting MARKETING_VERSION)"
BUILD="$(setting CURRENT_PROJECT_VERSION)"
TEAM_ID="$(setting DEVELOPMENT_TEAM)"
FEED_URL="$(setting SPARKLE_FEED_URL)"
PUBLIC_KEY="$(setting SPARKLE_PUBLIC_ED_KEY)"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$BUILD" =~ ^[0-9]+$ && -n "$TEAM_ID" ]] ||
    fail "invalid version, build or team in project.yml"
[[ -n "$FEED_URL" && -n "$PUBLIC_KEY" ]] || fail "missing Sparkle feed URL or public key"
log "VidClipX $VERSION ($BUILD), team $TEAM_ID"

# --- Archive and export -----------------------------------------------------------------

log "Archiving (Release)"
xcodebuild -project "$PROJECT" -scheme VidClipX -configuration Release \
    -derivedDataPath "$DERIVED" -destination 'generic/platform=macOS' \
    -archivePath "$WORK/VidClipX.xcarchive" -quiet archive

for tool in generate_appcast generate_keys; do
    [[ -x "$SPARKLE_BIN/$tool" ]] || fail "Sparkle tool $tool not found in $SPARKLE_BIN"
done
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

: > "$ARTIFACTS/notarization.txt"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$WORK/VidClipX-notarize.zip"
notarize "$WORK/VidClipX-notarize.zip"
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"

# --- Update zip and dmg -----------------------------------------------------------------

ZIP="$ARTIFACTS/VidClipX-$VERSION.zip"
DMG="$ARTIFACTS/VidClipX-$VERSION.dmg"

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
bash "$SOURCE/scripts/release-appcast.sh" "$SPARKLE_BIN" "$FEED_URL" "$REPO_URL" \
    "$VERSION" "$BUILD" "$ZIP" "$SOURCE/docs/release-notes/$VERSION.html" "$ARTIFACTS/appcast.xml" "$PUBLIC_KEY"

# --- Final checks -----------------------------------------------------------------------

log "Gatekeeper and stapler checks"
spctl -a -vv "$APP"
spctl -a -vv -t open --context context:primary-signature "$DMG"
xcrun stapler validate "$APP"
xcrun stapler validate "$DMG"

# Check the app as a user receives it, from inside the dmg.
MOUNT="$WORK/mount"
mkdir "$MOUNT"
hdiutil attach -nobrowse -readonly -mountpoint "$MOUNT" "$DMG" >/dev/null
spctl -a -vv "$MOUNT/VidClipX.app"
xcrun stapler validate "$MOUNT/VidClipX.app"
hdiutil detach "$MOUNT" -quiet
MOUNT=

# Verify the actual Sparkle payload as well as the disk image copy.
mkdir "$WORK/update-check"
ditto -x -k "$ZIP" "$WORK/update-check"
UPDATE_APP="$WORK/update-check/VidClipX.app"
codesign --verify --deep --strict "$UPDATE_APP"
spctl -a -vv "$UPDATE_APP"
xcrun stapler validate "$UPDATE_APP"

release_manifest "$ARTIFACTS" "$COMMIT" "$VERSION" "$BUILD" > "$ARTIFACTS/manifest.txt"
if [[ -e "$OUT" ]]; then
    mv "$OUT" "$RELEASE_STAGE/previous"
fi
mv "$ARTIFACTS" "$OUT"

log "Release $VERSION ($BUILD) for $COMMIT ready in $OUT"
ls -lh "$OUT/VidClipX-$VERSION.dmg" "$OUT/VidClipX-$VERSION.zip" "$OUT/appcast.xml" "$OUT/manifest.txt"
cat "$OUT/notarization.txt"
echo "Publish with: mise run publish   (see docs/RELEASING.md)"
