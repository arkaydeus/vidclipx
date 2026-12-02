# Shared by release.sh and publish.sh. Both run from the checkout root.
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
