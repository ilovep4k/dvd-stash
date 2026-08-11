#!/bin/zsh
# Serve a DVD library with the headless core — one command:
#   ./scripts/serve-library.sh /Volumes/DVD
# App data (thumb cache, logs) lands in ~/.dvd-stash; metadata plugins are
# read from the repo's scrapers/ during development.
set -euo pipefail
cd "$(dirname "$0")/.."
LIBRARY="${1:?usage: serve-library.sh /path/to/library}"
# Fail here, loudly, if macOS is blocking this terminal from the volume —
# "library empty" and "library unreadable" must never look alike.
if ! ls "$LIBRARY" > /dev/null 2>&1; then
  echo "Cannot read $LIBRARY — macOS is blocking this app from network volumes."
  echo "Fix: System Settings → Privacy & Security → Files & Folders (or Full"
  echo "Disk Access) → enable Terminal for Network Volumes, then run this again."
  exit 1
fi
npm run build > /dev/null
STASH_LIBRARY="$LIBRARY" \
STASH_DATA="${STASH_DATA:-$HOME/.dvd-stash}" \
STASH_SCRAPERS="${STASH_SCRAPERS:-$PWD/scrapers}" \
STASH_PORT="${STASH_PORT:-8790}" \
node packages/core/dist/main.js
