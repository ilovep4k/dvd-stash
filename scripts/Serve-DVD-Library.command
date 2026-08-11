#!/bin/zsh
# Double-clickable launcher: serves /Volumes/DVD with the DVD Stash core.
# Runs under Terminal's permissions, which can read network volumes.
cd "$(dirname "$0")/.."
exec ./scripts/serve-library.sh "${STASH_LIBRARY_PATH:-/Volumes/DVD/DVDISO}"
