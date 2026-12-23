#!/usr/bin/env bash
# Build Cue and install it for this user.
# Usage: Scripts/install.sh [--no-open]
# It is installed in ~/Applications, so no administrator is needed.
# The copy it replaces is kept beside it as "... (previous).app".
# Set CODESIGN_IDENTITY to sign with a certificate, so that macOS keeps the permissions over an update.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
APP_NAME="Cue"
TARGET_DIR="${HOME}/Applications"
TARGET="${TARGET_DIR}/${APP_NAME}.app"
PREVIOUS="${TARGET_DIR}/${APP_NAME} (previous).app"
OPEN_AFTER=1
[[ "${1:-}" == "--no-open" ]] && OPEN_AFTER=0

[[ "$(uname -s)" == "Darwin" && "$(uname -m)" == "arm64" ]] || { echo "This needs a Mac with Apple Silicon." >&2; exit 1; }
[[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ]] || { echo "This needs macOS 14 or later." >&2; exit 1; }
xcode-select -p >/dev/null 2>&1 || { echo "Install the Command Line Tools first: xcode-select --install" >&2; exit 1; }
if ! command -v cmake >/dev/null; then
  command -v brew >/dev/null || { echo "Install cmake first, for example with Homebrew: https://brew.sh" >&2; exit 1; }
  brew install cmake
fi

require_quit() {
  if pgrep -f "${TARGET}/Contents/MacOS/" >/dev/null; then
    echo "${APP_NAME} is running. Choose Quit in its menu-bar icon, then run this again." >&2
    exit 1
  fi
}

require_quit
# Nothing here needs a key, and none should get into the app.
unset OPENAI_API_KEY ANTHROPIC_API_KEY CUE_LIVE_OPENAI
Scripts/package.sh --skip-cli --out "$PWD/dist/install"
BUILT="$PWD/dist/install/${APP_NAME}.app"
for part in "Contents/Helpers/whisper-helper" "Contents/Resources/ggml-silero-v6.2.0.bin"; do
  [[ -e "${BUILT}/${part}" ]] || { echo "The build is incomplete: ${part} is missing." >&2; exit 1; }
done

require_quit
mkdir -p "$TARGET_DIR"
NEW="${TARGET_DIR}/.${APP_NAME}.new"
rm -rf "$NEW"
ditto "$BUILT" "$NEW"
codesign --verify --deep --strict "$NEW"
if [[ -d "$TARGET" ]]; then
  rm -rf "$PREVIOUS"
  mv "$TARGET" "$PREVIOUS"
fi
mv "$NEW" "$TARGET"
echo "Installed: ${TARGET}"
if [[ "$OPEN_AFTER" -eq 1 ]]; then
  open "$TARGET"
  echo "Settings are open. Follow the page from top to bottom."
fi
