#!/usr/bin/env bash
set -euo pipefail

# Build and assemble a locally double-clickable SkySteer.app bundle (+ skysteer CLI).
# Usage:
#   Scripts/package.sh [--out <dir>] [--open] [--skip-cli]
# Environment:
#   CODESIGN_IDENTITY   Signing identity passed to codesign (default: "-" ad-hoc)

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${ROOT_DIR}/dist"
OPEN_AFTER=0
BUILD_CLI=1

while [[ $# -gt 0 ]]; do
  case "$1" in
    --out)
      [[ $# -ge 2 ]] || { echo "Error: --out requires a directory argument." >&2; exit 2; }
      OUT_DIR="$2"
      shift 2
      ;;
    --open)
      OPEN_AFTER=1
      shift
      ;;
    --skip-cli)
      BUILD_CLI=0
      shift
      ;;
    -h|--help)
      sed -n '3,8s/^# //p' "$0"
      exit 0
      ;;
    *)
      echo "Error: unknown option '$1'." >&2
      exit 2
      ;;
  esac
done

cd "$ROOT_DIR"

echo "[1/5] Building SkySteerApp (release)..."
swift build -c release --product SkySteerApp

if [[ "$BUILD_CLI" -eq 1 ]]; then
  echo "[1b/5] Building skysteer CLI (release)..."
  swift build -c release --product skysteer
fi

BIN_DIR="$(swift build -c release --show-bin-path)"
APP_BIN="${BIN_DIR}/SkySteerApp"
CLI_BIN="${BIN_DIR}/skysteer"

if [[ ! -x "$APP_BIN" ]]; then
  echo "Error: release binary not found at $APP_BIN" >&2
  exit 1
fi

APP_BUNDLE="${OUT_DIR}/SkySteer.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

echo "[2/5] Assembling ${APP_BUNDLE}..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$APP_BIN" "${MACOS_DIR}/SkySteerApp"
chmod +x "${MACOS_DIR}/SkySteerApp"
printf 'APPL????' > "${CONTENTS_DIR}/PkgInfo"

if [[ -f "${ROOT_DIR}/Support/Info.plist" ]]; then
  echo "      Using Support/Info.plist"
  cp "${ROOT_DIR}/Support/Info.plist" "${CONTENTS_DIR}/Info.plist"
else
  echo "      Support/Info.plist not found; generating default Info.plist"
  cat > "${CONTENTS_DIR}/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>SkySteer</string>
  <key>CFBundleExecutable</key>
  <string>SkySteerApp</string>
  <key>CFBundleIdentifier</key>
  <string>io.github.withalignai.skysteer</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>SkySteer</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSScreenCaptureUsageDescription</key>
  <string>SkySteer captures your main display to plan and verify actions before clicking.</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>SkySteer uses the microphone only when you talk to issue voice commands.</string>
</dict>
</plist>
PLIST
fi

if [[ -d "${ROOT_DIR}/Support/Assets" ]]; then
  echo "      Copying Support/Assets into Contents/Resources"
  cp -R "${ROOT_DIR}/Support/Assets/." "${RESOURCES_DIR}/"
fi

if [[ "$BUILD_CLI" -eq 1 && -x "$CLI_BIN" ]]; then
  mkdir -p "${OUT_DIR}/bin"
  cp "$CLI_BIN" "${OUT_DIR}/bin/skysteer"
  chmod +x "${OUT_DIR}/bin/skysteer"
fi

echo "[3/5] Validating Info.plist..."
plutil -lint "${CONTENTS_DIR}/Info.plist"

BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${CONTENTS_DIR}/Info.plist" 2>/dev/null || echo 'io.github.withalignai.skysteer')"
BUNDLE_EXEC="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "${CONTENTS_DIR}/Info.plist" 2>/dev/null || echo 'SkySteerApp')"

if [[ ! -x "${MACOS_DIR}/${BUNDLE_EXEC}" ]]; then
  echo "Error: CFBundleExecutable '${BUNDLE_EXEC}' does not exist or is not executable in ${MACOS_DIR}" >&2
  exit 1
fi

SIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
echo "[4/5] Signing bundle (identity='${SIGN_IDENTITY}', identifier='${BUNDLE_ID}')..."
codesign --force --deep --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID" "$APP_BUNDLE"

echo "[5/5] Verifying bundle structure and code signature..."
codesign --verify --deep --strict "$APP_BUNDLE"
file "${MACOS_DIR}/${BUNDLE_EXEC}"

echo ""
echo "Package ready: ${APP_BUNDLE}"
if [[ "$BUILD_CLI" -eq 1 && -x "${OUT_DIR}/bin/skysteer" ]]; then
  echo "CLI binary:    ${OUT_DIR}/bin/skysteer"
fi
echo "Launch with:   open \"${APP_BUNDLE}\""

if [[ "$OPEN_AFTER" -eq 1 ]]; then
  open "$APP_BUNDLE"
fi
