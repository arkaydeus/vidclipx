#!/usr/bin/env bash
# Installs VidClipX on this Mac (`mise run install`, see README.md and docs/RELEASING.md):
#
#   1. builds the Release configuration into build/InstallDerivedData, signed with the
#      Developer ID certificate when the keychain has one for the project's team and ad-hoc
#      otherwise. Nothing is notarized. With --from-release it instead takes the app from the
#      notarized dmg that `mise run release` left in build/release/, without building;
#   2. quits a running VidClipX through Apple events and waits for it to exit;
#   3. replaces VidClipX.app with a verified copy, retaining the old app until the new
#      one passes final verification; prints the installed version.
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
DETACH_FAILED=0
STAGE=""
PROMOTING=0

detach_dmg() {
    [[ -n "$MOUNT" ]] || return 0
    if ! hdiutil detach "$MOUNT" -quiet; then
        sleep 1
        if ! hdiutil detach "$MOUNT" -quiet; then
            DETACH_FAILED=1
            printf 'error: could not detach the release disk image; run hdiutil detach "%s" before removing "%s"\n' "$MOUNT" "$WORK" >&2
            return 1
        fi
    fi
    MOUNT=""
}

rollback_install() {
    # If the staged app disappeared, the promotion rename succeeded. Move it aside
    # before restoring the backup. Either failed rename leaves staging for recovery.
    if (( PROMOTING )) && [[ ! -e "$STAGED_APP" ]]; then
        rename_app "$DEST" "$STAGED_APP" || return 1
    fi
    if [[ -d "$STAGE/previous.app" ]]; then
        [[ ! -e "$DEST" && ! -L "$DEST" ]] || return 1
        rename_app "$STAGE/previous.app" "$DEST" || return 1
    fi
}

cleanup() {
    local status=$?
    trap '' INT TERM
    cleanup_quit || status=1
    if [[ -n "$STAGE" ]]; then
        if (( COMMITTED )) || rollback_install; then
            rm -rf "$STAGE" || status=1
        else
            printf 'error: rollback failed; inspect the retained app bundles in "%s"\n' "$STAGE" >&2
            status=1
        fi
    fi
    if (( ! DETACH_FAILED )); then
        detach_dmg || status=1
    fi
    if [[ -n "$WORK" && -z "$MOUNT" ]]; then
        rm -rf "$WORK" || status=1
    fi
    exit "$status"
}
COMMITTED=0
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
lock_app_directory "$DEST_DIR" 8
if [[ -e "$DEST" || -L "$DEST" ]]; then
    check_replaceable "$DEST" "$HINT"
fi

TEAM_ID="$(awk '$1 == "DEVELOPMENT_TEAM:" && !found { print $2; found = 1 }' project.yml)"
REQUIREMENT=""

verify_bundle() {
    local app="$1" id
    id="$(plist_value "$app" CFBundleIdentifier)" || id=""
    [[ "$id" == "$BUNDLE_ID" ]] || fail "$app has bundle ID '${id:-unknown}', expected $BUNDLE_ID"
    if [[ -n "$REQUIREMENT" ]]; then
        codesign --verify --deep --strict -R="$REQUIREMENT" "$app" ||
            fail "$app is not a valid Developer ID Application signed by team $TEAM_ID"
    else
        codesign --verify --deep --strict "$app" || fail "$app does not pass codesign --verify --deep --strict"
    fi
}

# --- Get the app ------------------------------------------------------------------------

if (( FROM_RELEASE )); then
    [[ "$TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] || fail "missing or invalid Release DEVELOPMENT_TEAM in project.yml"
    REQUIREMENT="anchor apple generic and identifier \"$BUNDLE_ID\" and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"$TEAM_ID\""
    MANIFEST="$OUT/manifest.txt"
    EXPECTED_DIGEST=""
    if [[ -f "$MANIFEST" ]]; then
        VERSION="$(awk '$1 == "version" { print $2 }' "$MANIFEST")"
        [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "invalid version in $MANIFEST"
        DMG="$OUT/VidClipX-$VERSION.dmg"
        EXPECTED_DIGEST="$(awk -v name="${DMG##*/}" 'NF == 2 && $2 == name { print $1 }' "$MANIFEST")"
        [[ "$EXPECTED_DIGEST" =~ ^[a-f0-9]{64}$ ]] || fail "missing or invalid SHA-256 for $DMG in $MANIFEST"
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
    WORK="$(mktemp -d "${TMPDIR:-/tmp}/vidclipx-install.XXXXXXXXXX")"
    if [[ -n "$EXPECTED_DIGEST" ]]; then
        # Mount the same private copy we hash, even if another release replaces the original.
        cp "$DMG" "$WORK/${DMG##*/}"
        DMG="$WORK/${DMG##*/}"
        DIGEST="$(shasum -a 256 <"$DMG")"
        [[ "${DIGEST%% *}" == "$EXPECTED_DIGEST" ]] || fail "SHA-256 mismatch for ${DMG##*/} in $MANIFEST"
    fi
    MOUNT="$WORK/mount"
    mkdir "$MOUNT"
    hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "$MOUNT" "$DMG" >/dev/null ||
        { MOUNT=""; fail "could not mount $DMG"; }
    APP="$MOUNT/VidClipX.app"
    [[ -d "$APP" && ! -L "$APP" ]] || fail "$DMG does not contain VidClipX.app"
    verify_bundle "$APP"
    xcrun stapler validate -q "$APP" ||
        fail "could not validate the stapled notarization ticket for $APP"
    ASSESSMENT="$(LC_ALL=C spctl --assess --type execute --verbose=2 "$APP" 2>&1)" ||
        fail "Gatekeeper rejected $APP: $ASSESSMENT"
    grep -Fxq 'source=Notarized Developer ID' <<<"$ASSESSMENT" ||
        fail "Gatekeeper did not identify $APP as Notarized Developer ID: $ASSESSMENT"
else
    # XcodeGen comes from the version pinned in mise.toml; `mise run install` puts it on PATH.
    command -v xcodegen >/dev/null || fail "XcodeGen not found; run 'mise run install'"
    DERIVED="build/InstallDerivedData"
    mkdir -p "$DERIVED"
    lock_app_directory "$DERIVED" 7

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
        # validation would refuse to load the embedded Sparkle.framework, so turn it off here.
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

# --- Replace the installed copy ---------------------------------------------------------

# Copy next to the destination first, so a failed copy leaves the installed app alone and the
# final swap is a rename on the same volume. The staging folder has no .app extension, so
# Launch Services doesn't pick it up.
STAGE="$(mktemp -d "$DEST_DIR/.VidClipX-install.XXXXXX")"
STAGED_APP="$STAGE/VidClipX.app"
log "Copying to $DEST"
ditto "$APP" "$STAGED_APP"
if (( ! FROM_RELEASE )); then
    exec 7<&-
fi
detach_dmg || exit 1
verify_bundle "$STAGED_APP"
VERSION="$(plist_value "$STAGED_APP" CFBundleShortVersionString)" || fail "$STAGED_APP has no version"
BUILD="$(plist_value "$STAGED_APP" CFBundleVersion)" || fail "$STAGED_APP has no build number"
[[ -n "$VERSION" && -n "$BUILD" ]] || fail "$STAGED_APP has an empty version or build number"

quit_app "$BUNDLE_ID"
if [[ -e "$DEST" || -L "$DEST" ]]; then
    check_replaceable "$DEST" "$HINT"
    rename_app "$DEST" "$STAGE/previous.app" || fail "could not move aside the old $DEST$HINT"
fi
PROMOTING=1
rename_app "$STAGED_APP" "$DEST" || fail "could not install $DEST"

# --- Check ------------------------------------------------------------------------------

verify_bundle "$DEST"
# awk reads all of its input: exiting early can make codesign fail with SIGPIPE under pipefail.
AUTHORITY="$(codesign -dvv "$DEST" 2>&1 | awk -F= '$1 == "Authority" && !found { print $2; found = 1 }')"
COMMITTED=1

log "Installed VidClipX $VERSION ($BUILD) at $DEST"
echo "Signature: ${AUTHORITY:-ad-hoc} (codesign --verify --deep --strict passed)"
if [[ -e "$OTHER" ]]; then
    echo "note: another copy is installed at $OTHER; 'mise run uninstall' removes both."
fi

if (( OPEN )); then
    open "$DEST"
fi
