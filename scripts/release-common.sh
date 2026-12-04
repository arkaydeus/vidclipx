# Shared by release.sh, publish.sh, install.sh and uninstall.sh. All run from the checkout root.
REPO="arkaydeus/vidclipx"
REPO_URL="https://github.com/$REPO"
OUT="build/release"

fail() { printf 'error: %s\n' "$*" >&2; exit 1; }

lock_release() {
    mkdir -p build
    mkdir build/.release-lock 2>/dev/null ||
        fail "release or publish is already active in this checkout (see docs/RELEASING.md)"
    trap cleanup_release EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
}

cleanup_release() {
    if [[ -n "${MOUNT:-}" ]]; then
        hdiutil detach "$MOUNT" -quiet >/dev/null 2>&1 || true
    fi
    if [[ -n "${RELEASE_STAGE:-}" ]]; then
        # Restore the previous verified set if promotion was interrupted between renames.
        if [[ -d "$RELEASE_STAGE/previous" && ! -e "$OUT" ]]; then
            mv "$RELEASE_STAGE/previous" "$OUT" ||
                { printf 'Previous verified release saved at %s/previous\n' "$RELEASE_STAGE" >&2; return; }
        fi
        rm -rf "$RELEASE_STAGE"
    fi
    rmdir build/.release-lock
}

clean_commit() {
    local status
    status="$(git status --porcelain)" || return
    [[ -z "$status" ]] || fail "working tree is not clean; commit release inputs first"
    git rev-parse --verify HEAD
}

release_manifest() (
    cd "$1" || exit 1
    local commit="$2" version="$3" build="$4"
    printf 'commit %s\nversion %s\nbuild %s\n' "$commit" "$version" "$build"
    shasum -a 256 "VidClipX-$version.dmg" "VidClipX-$version.zip" appcast.xml
)

# --- Installed app (install.sh and uninstall.sh) ----------------------------------------

BUNDLE_ID="com.arktech.vidclipx"
# The system-wide Applications folder. Overridable only so the tests can use a temp folder.
SYSTEM_APPS="${VIDCLIPX_APPLICATIONS_DIR:-/Applications}"
USER_APPS="$HOME/Applications"

app_running() { [[ -n "$(lsappinfo find "bundleid=$1")" ]]; }

plist_value() { plutil -extract "$2" raw -o - "$1/Contents/Info.plist" 2>/dev/null; }

# Refuses to touch an existing bundle that isn't VidClipX or that we couldn't remove without
# sudo (for example files owned by root).
check_replaceable() {
    local app="$1" hint="$2" id
    id="$(plist_value "$app" CFBundleIdentifier)" || id=""
    [[ "$id" == "$BUNDLE_ID" ]] ||
        fail "$app is not VidClipX (bundle ID '${id:-unknown}'); not touching it"
    [[ -w "$(dirname "$app")" && -z "$(find "$app" ! -user "$(id -u)" -print -quit)" ]] ||
        fail "$app has files owned by another user and can't be removed without sudo, which this task never uses. Remove it in Finder$hint"
}

# Quits every running copy with the given bundle ID through Apple events, so the app saves its
# state as it does on Cmd-Q, and waits until it has exited. Never force-quits.
quit_app() {
    local id="$1" limit="${VIDCLIPX_QUIT_TIMEOUT:-30}" ticks=0 sent=-100 pid="" err status
    app_running "$id" || return 0
    echo "Quitting the running VidClipX ($id)"
    err="$(mktemp -t vidclipx-quit)"
    while app_running "$id"; do
        if [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then
            status=0
            wait "$pid" || status=$?
            pid=""
            # A failed quit (Automation permission denied, quit cancelled) won't fix itself.
            if (( status != 0 )); then
                status="$(tr '\n' ' ' <"$err")"
                rm -f "$err"
                fail "could not quit VidClipX: $status
Quit it yourself (or allow Automation in System Settings > Privacy & Security) and run the task again."
            fi
        fi
        # Ask again every few seconds in case more than one copy is running.
        if [[ -z "$pid" ]] && (( ticks - sent >= 20 )); then
            osascript -e "if application id \"$id\" is running then tell application id \"$id\" to quit" \
                >/dev/null 2>"$err" &
            pid=$!
            sent=$ticks
        fi
        if (( ticks >= limit * 4 )); then
            [[ -z "$pid" ]] || kill "$pid" 2>/dev/null || true
            rm -f "$err"
            fail "VidClipX did not quit within ${limit}s (it may be showing a dialog). Quit it and run the task again."
        fi
        sleep 0.25
        ticks=$((ticks + 1))
    done
    if [[ -n "$pid" ]]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
    rm -f "$err"
}
