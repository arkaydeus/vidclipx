#!/usr/bin/env bash
# Removes VidClipX from this Mac (`mise run uninstall`): quits a running copy and deletes
# VidClipX.app from /Applications and ~/Applications. User data (settings, managed tools,
# autosaves, caches and the library folder) is left alone; the script prints where it is.
# Never uses sudo.
set -euo pipefail

cd "$(dirname "$0")/.."

source scripts/release-common.sh

for arg in "$@"; do
    case "$arg" in
        -h|--help) echo "usage: mise run uninstall"; exit 0 ;;
        *) echo "error: unknown argument '$arg'" >&2; echo "usage: mise run uninstall" >&2; exit 64 ;;
    esac
done

INSTALLED=()
for app in "$SYSTEM_APPS/VidClipX.app" "$USER_APPS/VidClipX.app"; do
    if [[ -e "$app" ]]; then
        check_replaceable "$app" "."
        INSTALLED+=("$app")
    fi
done

if (( ${#INSTALLED[@]} == 0 )); then
    echo "VidClipX is not installed in $SYSTEM_APPS or $USER_APPS."
else
    quit_app "$BUNDLE_ID"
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
