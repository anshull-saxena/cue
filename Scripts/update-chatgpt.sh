#!/usr/bin/env bash
# Get the latest version of this branch and install it.
# Usage: Scripts/update-chatgpt.sh [--no-open]
# Stops when there are local changes or the branch has gone its own way, so nothing of yours is ever overwritten.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
if [[ -n "$(git status --porcelain)" ]]; then
  echo "This checkout has local changes. Commit or stash them, then run this again." >&2
  exit 1
fi
git pull --ff-only
exec Scripts/install-chatgpt.sh "$@"
