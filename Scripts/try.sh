#!/bin/bash
# Build a trial copy without replacing the normal package or using a shell key.
set -euo pipefail
unset OPENAI_API_KEY
cd "$(dirname "$0")/.."

if (( $# )); then
  echo "Usage: Scripts/try.sh" >&2
  exit 2
fi
if [[ ! -f Sources/LiveBrain/LiveBrain.swift ]] || grep -q 'SKYSTEER_BRAIN' Sources/SkySteerApp/*.swift; then
  echo "This checkout predates the single Live CU app. Use the current SkySteer trial checkout." >&2
  exit 1
fi

require_quit() {
  if pgrep -x SkySteerApp >/dev/null; then
    echo "SkySteer is running. Choose Quit SkySteer in the menu bar, then run Scripts/try.sh again." >&2
    exit 1
  elif [[ $? != 1 ]]; then
    echo "Cannot check whether SkySteer is running. Stopping before launch." >&2
    exit 1
  fi
}

require_quit
out="$PWD/dist/try"
CODESIGN_IDENTITY=- Scripts/package.sh --skip-cli --out "$out"
require_quit
echo "Opening SkySteer. Use the cursor icon in the menu bar to find Settings."
open --env OPENAI_API_KEY= "$out/SkySteer.app"
