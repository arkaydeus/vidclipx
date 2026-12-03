#!/usr/bin/env bash
# Regenerates the placeholder app icon in App/Resources/Assets.xcassets/AppIcon.appiconset.
# The PNGs are committed, so this only needs to run when scripts/make-icon.swift changes.
set -euo pipefail

cd "$(dirname "$0")/.."
ICONSET="App/Resources/Assets.xcassets/AppIcon.appiconset"
mkdir -p "$ICONSET"

master="$(mktemp -d)/icon-1024.png"
swift scripts/make-icon.swift "$master"

for size in 16 32 64 128 256 512 1024; do
    sips -z "$size" "$size" "$master" --out "$ICONSET/icon_${size}.png" >/dev/null
done

cat > "$ICONSET/Contents.json" <<'JSON'
{
  "images" : [
    { "filename" : "icon_16.png",   "idiom" : "mac", "scale" : "1x", "size" : "16x16" },
    { "filename" : "icon_32.png",   "idiom" : "mac", "scale" : "2x", "size" : "16x16" },
    { "filename" : "icon_32.png",   "idiom" : "mac", "scale" : "1x", "size" : "32x32" },
    { "filename" : "icon_64.png",   "idiom" : "mac", "scale" : "2x", "size" : "32x32" },
    { "filename" : "icon_128.png",  "idiom" : "mac", "scale" : "1x", "size" : "128x128" },
    { "filename" : "icon_256.png",  "idiom" : "mac", "scale" : "2x", "size" : "128x128" },
    { "filename" : "icon_256.png",  "idiom" : "mac", "scale" : "1x", "size" : "256x256" },
    { "filename" : "icon_512.png",  "idiom" : "mac", "scale" : "2x", "size" : "256x256" },
    { "filename" : "icon_512.png",  "idiom" : "mac", "scale" : "1x", "size" : "512x512" },
    { "filename" : "icon_1024.png", "idiom" : "mac", "scale" : "2x", "size" : "512x512" }
  ],
  "info" : { "author" : "xcode", "version" : 1 }
}
JSON

echo "Wrote $ICONSET"
