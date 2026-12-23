#!/usr/bin/env bash
# Draw the app icon from CueMark and write Support/Assets/AppIcon.icns and docs/icon.png.
# Usage: Scripts/icon.sh   (needs Xcode, as it runs a test)
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
CUE_RENDER_DIR="$work" swift test --filter SetupViewTests/testDrawsTheAppIcon
mkdir "$work/AppIcon.iconset"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$work/app-icon.png" --out "$work/AppIcon.iconset/icon_${size}x${size}.png" >/dev/null
  sips -z "$((size * 2))" "$((size * 2))" "$work/app-icon.png" --out "$work/AppIcon.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$work/AppIcon.iconset" -o Support/Assets/AppIcon.icns
cp "$work/AppIcon.iconset/icon_256x256.png" docs/icon.png
