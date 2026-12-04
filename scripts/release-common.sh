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

app_running() {
    local running
    running="$(lsappinfo find "bundleid=$1")" ||
        fail "could not query Launch Services for $1; check that this is a logged-in macOS session"
    [[ -n "$running" ]]
}

plist_value() { plutil -extract "$2" raw -o - "$1/Contents/Info.plist" 2>/dev/null; }

# Lock the directory via an open descriptor owned by the calling shell. BSD flock follows
# the directory across path aliases and releases automatically when the descriptor closes.
lock_app_directory() {
    local directory="$1" fd="$2" status=0
    case "$fd" in
        7) exec 7<"$directory" ;;
        8) exec 8<"$directory" ;;
        9) exec 9<"$directory" ;;
    esac || fail "could not open $directory for locking"
    /usr/bin/perl -MFcntl=:flock -e '
        exit 0 if flock(STDIN, LOCK_EX | LOCK_NB);
        exit 75 if $!{EWOULDBLOCK};
        die "flock: $!\n";
    ' <&"$fd" || status=$?
    case "$status" in
        0) ;;
        75) fail "another VidClipX operation is active in $directory; retry when it finishes" ;;
        *) fail "could not lock $directory" ;;
    esac
}

# Use rename(2) so an unexpected destination directory cannot turn a move into a nested copy.
rename_app() {
    perl -e 'rename($ARGV[0], $ARGV[1]) or die "rename $ARGV[0] to $ARGV[1]: $!\n"' "$1" "$2"
}

# Refuses to touch an existing bundle that isn't VidClipX or that we couldn't remove without
# sudo (for example files owned by root).
check_replaceable() {
    local app="$1" hint="$2" id foreign_owner
    [[ -d "$app" && ! -L "$app" ]] || fail "$app is not a VidClipX app bundle"
    id="$(plist_value "$app" CFBundleIdentifier)" || id=""
    [[ "$id" == "$BUNDLE_ID" ]] ||
        fail "$app is not VidClipX (bundle ID '${id:-unknown}'); not touching it"
    [[ -w "$(dirname "$app")" ]] ||
        fail "$(dirname "$app") is not writable. Remove $app in Finder$hint"
    foreign_owner="$(find "$app" ! -user "$(id -u)" -print -quit)" ||
        fail "could not check ownership of $app"
    [[ -z "$foreign_owner" ]] ||
        fail "$app has files owned by another user. Remove it in Finder$hint"
}

QUIT_PID=""
QUIT_ERROR=""
cleanup_quit() {
    if [[ -n "$QUIT_PID" ]]; then
        kill "$QUIT_PID" 2>/dev/null || true
        wait "$QUIT_PID" 2>/dev/null || true
        QUIT_PID=""
    fi
    if [[ -n "$QUIT_ERROR" ]]; then
        rm -f "$QUIT_ERROR"
        QUIT_ERROR=""
    fi
}

# Quits every running copy with the given bundle ID through Apple events, so the app saves its
# state as it does on Cmd-Q, and waits until it has exited. Never force-quits.
quit_app() {
    local id="$1" limit="${VIDCLIPX_QUIT_TIMEOUT:-30}" ticks=0 sent=-100 status
    app_running "$id" || return 0
    echo "Quitting the running VidClipX ($id)"
    QUIT_ERROR="$(mktemp "${TMPDIR:-/tmp}/vidclipx-quit.XXXXXXXXXX")"
    while app_running "$id"; do
        if [[ -n "$QUIT_PID" ]] && ! kill -0 "$QUIT_PID" 2>/dev/null; then
            status=0
            wait "$QUIT_PID" || status=$?
            QUIT_PID=""
            # A failed quit (Automation permission denied, quit cancelled) won't fix itself.
            if (( status != 0 )); then
                status="$(tr '\n' ' ' <"$QUIT_ERROR")"
                fail "could not quit VidClipX: $status
Quit it yourself (or allow Automation in System Settings > Privacy & Security) and run the task again."
            fi
        fi
        # Ask again every few seconds in case more than one copy is running.
        if [[ -z "$QUIT_PID" ]] && (( ticks - sent >= 20 )); then
            osascript -e "if application id \"$id\" is running then tell application id \"$id\" to quit" \
                >/dev/null 2>"$QUIT_ERROR" &
            QUIT_PID=$!
            sent=$ticks
        fi
        if (( ticks >= limit * 4 )); then
            fail "VidClipX did not quit within ${limit}s (it may be showing a dialog). Quit it and run the task again."
        fi
        sleep 0.25
        ticks=$((ticks + 1))
    done
    cleanup_quit
}
