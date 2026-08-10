#!/bin/zsh
# Serve a DVD library with the headless core — one command:
#   ./scripts/serve-library.sh /Volumes/DVD
# App data (thumb cache, logs) lands in ~/.dvd-stash; metadata plugins are
# read from the repo's scrapers/ during development.
set -euo pipefail
cd "$(dirname "$0")/.."
LIBRARY="${1:?usage: serve-library.sh /path/to/library}"
npm run build > /dev/null
STASH_LIBRARY="$LIBRARY" \
STASH_DATA="${STASH_DATA:-$HOME/.dvd-stash}" \
STASH_SCRAPERS="${STASH_SCRAPERS:-$PWD/scrapers}" \
STASH_PORT="${STASH_PORT:-8790}" \
node packages/core/dist/main.js
