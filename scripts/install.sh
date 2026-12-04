#!/usr/bin/env bash
# Installs VidClipX on this Mac (`mise run install`, see README.md and docs/RELEASING.md):
#
#   1. builds the Release configuration into build/InstallDerivedData, signed with the
#      Developer ID certificate when the keychain has one for the project's team and ad-hoc
#      otherwise. Nothing is notarized. With --from-release it instead takes the app from the
#      notarized dmg that `mise run release` left in build/release/, without building;
#   2. quits a running VidClipX through Apple events and waits for it to exit;
#   3. removes the installed VidClipX.app and copies the new one in with ditto;
#   4. checks it with `codesign --verify --deep --strict` and prints its version.
#
# Installs into /Applications, or ~/Applications with --user. Never uses sudo.
# VIDCLIPX_ADHOC=1 signs ad-hoc even when a Developer ID certificate is available.
set -euo pipefail

cd "$(dirname "$0")/.."

source scripts/release-common.sh

usage() {
    echo "usage: mise run install [--open] [--from-release] [--user]"
    echo "   or: scripts/install.sh [--open] [--from-release] [--user]"
}

OPEN=0 FROM_RELEASE=0 USER_INSTALL=0
for arg in "$@"; do
    case "$arg" in
        --open) OPEN=1 ;;
        --from-release) FROM_RELEASE=1 ;;
        --user) USER_INSTALL=1 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "error: unknown argument '$arg'" >&2; usage >&2; exit 64 ;;
    esac
done

log() { printf '\n==> %s\n' "$*"; }

WORK=""
MOUNT=""
cleanup() {
    if [[ -n "$MOUNT" ]]; then
        hdiutil detach "$MOUNT" -quiet >/dev/null 2>&1 || true
    fi
    [[ -z "$WORK" ]] || rm -rf "$WORK"
    [[ -z "${STAGE:-}" ]] || rm -rf "$STAGE"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# --- Preflight: where to install --------------------------------------------------------

if (( USER_INSTALL )); then
    DEST_DIR="$USER_APPS"
    mkdir -p "$DEST_DIR" || fail "could not create $DEST_DIR"
    OTHER="$SYSTEM_APPS/VidClipX.app"
    HINT="."
else
    DEST_DIR="$SYSTEM_APPS"
    OTHER="$USER_APPS/VidClipX.app"
    HINT=", or run 'mise run install --user' to install into ~/Applications instead."
    [[ -d "$DEST_DIR" && -w "$DEST_DIR" ]] ||
        fail "$DEST_DIR is not writable by $(id -un), and this task never uses sudo.
Run 'mise run install --user' to install into ~/Applications instead."
fi
DEST="$DEST_DIR/VidClipX.app"
[[ ! -e "$DEST" ]] || check_replaceable "$DEST" "$HINT"

# --- Get the app ------------------------------------------------------------------------

if (( FROM_RELEASE )); then
    MANIFEST="$OUT/manifest.txt"
    if [[ -f "$MANIFEST" ]]; then
        VERSION="$(awk '$1 == "version" { print $2; exit }' "$MANIFEST")"
        DMG="$OUT/VidClipX-$VERSION.dmg"
    else
        DMGS=()
        for dmg in "$OUT"/VidClipX-*.dmg; do
            [[ -e "$dmg" ]] && DMGS+=("$dmg")
        done
        (( ${#DMGS[@]} == 1 )) ||
            fail "expected one VidClipX-<version>.dmg in $OUT, found ${#DMGS[@]}; run 'mise run release' first (docs/RELEASING.md)"
        DMG="${DMGS[0]}"
    fi
    [[ -f "$DMG" ]] || fail "$DMG not found; run 'mise run release' first (docs/RELEASING.md)"

    log "Installing from $DMG (no build)"
    WORK="$(mktemp -d -t vidclipx-install)"
    MOUNT="$WORK/mount"
    mkdir "$MOUNT"
    hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "$MOUNT" "$DMG" >/dev/null ||
        { MOUNT=""; fail "could not mount $DMG"; }
    APP="$MOUNT/VidClipX.app"
    [[ -d "$APP" ]] || fail "$DMG does not contain VidClipX.app"
    xcrun stapler validate -q "$APP" >/dev/null 2>&1 ||
        echo "warning: the app in $(basename "$DMG") has no stapled notarization ticket" >&2
else
    # XcodeGen comes from the version pinned in mise.toml; `mise run install` puts it on PATH.
    command -v xcodegen >/dev/null || fail "XcodeGen not found; run 'mise run install'"
    DERIVED="build/InstallDerivedData"
    TEAM_ID="$(awk '$1 == "DEVELOPMENT_TEAM:" { print $2; exit }' project.yml)"

    SIGN_ARGS=()
    IDENTITY=""
    if [[ "${VIDCLIPX_ADHOC:-0}" != 1 && -n "$TEAM_ID" ]]; then
        IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -v team="($TEAM_ID)\"" \
            '/"Developer ID Application: / && index($0, team) && !found { sub(/^[^"]*"/, ""); sub(/"$/, ""); print; found = 1 }')"
    fi
    if [[ -n "$IDENTITY" ]]; then
        SIGNING="$IDENTITY"
    else
        SIGNING="ad-hoc"
        # No certificate or team needed. Without a Team ID the hardened runtime's library
        # validation would refuse to load the embedded Sparkle.framework, so it is off, as in
        # Debug builds.
        SIGN_ARGS=(CODE_SIGN_STYLE=Manual "CODE_SIGN_IDENTITY=-" DEVELOPMENT_TEAM= OTHER_CODE_SIGN_FLAGS=
            ENABLE_HARDENED_RUNTIME=NO)
        if [[ "${VIDCLIPX_ADHOC:-0}" == 1 ]]; then
            echo "note: VIDCLIPX_ADHOC=1, so signing ad-hoc."
        else
            echo "note: no Developer ID Application certificate for team ${TEAM_ID:-?} in the keychain, so"
            echo "      signing ad-hoc. That's fine on this Mac, but an ad-hoc signed copy can't install"
            echo "      Sparkle updates; install a release (--from-release) for that."
        fi
    fi

    log "Generating the Xcode project"
    xcodegen generate >/dev/null

    log "Building Release into $DERIVED (signing: $SIGNING)"
    if ! xcodebuild -project VidClipX.xcodeproj -scheme VidClipX -configuration Release \
        -derivedDataPath "$DERIVED" -destination 'generic/platform=macOS' \
        ${SIGN_ARGS[@]+"${SIGN_ARGS[@]}"} -quiet build; then
        if [[ "$SIGNING" != ad-hoc ]]; then
            echo "If codesign failed with errSecInternalComponent, the login keychain is locked (as in an" >&2
            echo "SSH session): run 'security unlock-keychain' in this session, or VIDCLIPX_ADHOC=1." >&2
        fi
        fail "Release build failed"
    fi
    APP="$DERIVED/Build/Products/Release/VidClipX.app"
    [[ -d "$APP" ]] || fail "the build did not produce $APP"
fi

ID="$(plist_value "$APP" CFBundleIdentifier)" || ID=""
[[ "$ID" == "$BUNDLE_ID" ]] || fail "$APP has bundle ID '${ID:-unknown}', expected $BUNDLE_ID"
codesign --verify --deep --strict "$APP" || fail "$APP does not pass codesign --verify --deep --strict"

# --- Replace the installed copy ---------------------------------------------------------

# Copy next to the destination first, so a failed copy leaves the installed app alone and the
# final swap is a rename on the same volume. The staging folder has no .app extension, so
# Launch Services doesn't pick it up.
STAGE="$(mktemp -d "$DEST_DIR/.VidClipX-install.XXXXXX")"
log "Copying to $DEST"
ditto "$APP" "$STAGE/VidClipX.app"
if [[ -n "$MOUNT" ]]; then
    hdiutil detach "$MOUNT" -quiet >/dev/null 2>&1 || true
    MOUNT=""
fi

quit_app "$BUNDLE_ID"
if [[ -e "$DEST" ]]; then
    rm -rf "$DEST" || fail "could not remove the old $DEST$HINT"
fi
mv "$STAGE/VidClipX.app" "$DEST"
rmdir "$STAGE"
STAGE=""

# --- Check ------------------------------------------------------------------------------

codesign --verify --deep --strict "$DEST" || fail "installed $DEST does not pass codesign --verify --deep --strict"
VERSION="$(plist_value "$DEST" CFBundleShortVersionString)"
BUILD="$(plist_value "$DEST" CFBundleVersion)"
# awk reads all of its input: exiting early can make codesign fail with SIGPIPE under pipefail.
AUTHORITY="$(codesign -dvv "$DEST" 2>&1 | awk -F= '$1 == "Authority" && !found { print $2; found = 1 }')"

log "Installed VidClipX $VERSION ($BUILD) at $DEST"
echo "Signature: ${AUTHORITY:-ad-hoc} (codesign --verify --deep --strict passed)"
if [[ -e "$OTHER" ]]; then
    echo "note: another copy is installed at $OTHER; 'mise run uninstall' removes both."
fi

if (( OPEN )); then
    open "$DEST"
fi
