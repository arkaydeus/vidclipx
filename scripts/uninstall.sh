#!/usr/bin/env bash
# Removes VidClipX from this Mac (`mise run uninstall`): quits a running copy and deletes
# VidClipX.app from /Applications and ~/Applications (only ~/Applications with --user).
# Keeps user data (settings, managed tools, autosaves, caches and the library folder)
# and prints where it is stored.
# Never uses sudo.
set -euo pipefail

cd "$(dirname "$0")/.."

source scripts/release-common.sh

USER_ONLY=0
for arg in "$@"; do
    case "$arg" in
        --user) USER_ONLY=1 ;;
        -h|--help) echo "usage: mise run uninstall [--user]"; exit 0 ;;
        *) echo "error: unknown argument '$arg'" >&2; echo "usage: mise run uninstall [--user]" >&2; exit 64 ;;
    esac
done

trap 'trap "" INT TERM; cleanup_quit' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

LOCATIONS=()
HINT=", or run 'mise run uninstall --user' to remove only the copy in ~/Applications."
if (( ! USER_ONLY )) && [[ -d "$SYSTEM_APPS" ]]; then
    lock_app_directory "$SYSTEM_APPS" 8
    LOCATIONS+=("$SYSTEM_APPS")
fi
if [[ -d "$USER_APPS" ]] && { (( USER_ONLY )) || [[ ! "$USER_APPS" -ef "$SYSTEM_APPS" ]]; }; then
    lock_app_directory "$USER_APPS" 9
    LOCATIONS+=("$USER_APPS")
fi

INSTALLED=()
for directory in ${LOCATIONS[@]+"${LOCATIONS[@]}"}; do
    app="$directory/VidClipX.app"
    if [[ -e "$app" || -L "$app" ]]; then
        check_replaceable "$app" "$HINT"
        INSTALLED+=("$app")
    fi
done

if (( ${#INSTALLED[@]} == 0 )); then
    if (( USER_ONLY )); then
        echo "VidClipX is not installed in $USER_APPS."
    else
        echo "VidClipX is not installed in $SYSTEM_APPS or $USER_APPS."
    fi
else
    quit_app "$BUNDLE_ID"
    for app in "${INSTALLED[@]}"; do
        check_replaceable "$app" "$HINT"
    done
    for app in "${INSTALLED[@]}"; do
        rm -rf "$app" || fail "could not remove $app"
        echo "Removed $app"
    done
fi

LIBRARY="$(defaults read "$BUNDLE_ID" libraryFolderPath 2>/dev/null)" || LIBRARY=""
[[ -n "$LIBRARY" ]] || LIBRARY="$HOME/Movies/VidClipX"

DATA=()
for path in \
    "$HOME/Library/Application Support/VidClipX" \
    "$HOME/Library/Caches/VidClipX" \
    "$HOME/Library/Caches/$BUNDLE_ID" \
    "$HOME/Library/HTTPStorages/$BUNDLE_ID" \
    "$HOME/Library/Saved Application State/$BUNDLE_ID.savedState" \
    "$HOME/Library/Preferences/$BUNDLE_ID.plist" \
    "$LIBRARY"; do
    if [[ -e "$path" ]]; then
        DATA+=("$path")
    fi
done

echo
if (( ${#DATA[@]} == 0 )); then
    echo "No VidClipX user data found."
    exit 0
fi
echo "User data was left in place:"
for path in "${DATA[@]}"; do
    case "$path" in
        "$LIBRARY") echo "  $path   (library: downloads, exports and projects)" ;;
        */Application\ Support/*) echo "  $path   (managed tools, autosaved edits)" ;;
        */Preferences/*) echo "  $path   (settings; clear with 'defaults delete $BUNDLE_ID')" ;;
        *) echo "  $path" ;;
    esac
done
echo "Delete them by hand to remove VidClipX completely."
