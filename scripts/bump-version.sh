#!/usr/bin/env bash
# Sets MARKETING_VERSION in project.yml and increments CURRENT_PROJECT_VERSION (the build
# number Sparkle compares). Usage: scripts/bump-version.sh <version> [build]
set -euo pipefail

cd "$(dirname "$0")/.."

VERSION="${1:-}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "usage: $0 <x.y.z> [build]" >&2; exit 64; }
CURRENT="$(awk -F'"' '/^ *CURRENT_PROJECT_VERSION:/ { print $2; exit }' project.yml)"
BUILD="${2:-$((CURRENT + 1))}"
[[ "$BUILD" =~ ^[0-9]+$ && "$BUILD" -gt "$CURRENT" ]] ||
    { echo "build number must be an integer greater than $CURRENT" >&2; exit 64; }

sed -i '' -E \
    -e "s/^( *MARKETING_VERSION: )\"[^\"]*\"/\1\"$VERSION\"/" \
    -e "s/^( *CURRENT_PROJECT_VERSION: )\"[^\"]*\"/\1\"$BUILD\"/" \
    project.yml
echo "VidClipX $VERSION ($BUILD)"
