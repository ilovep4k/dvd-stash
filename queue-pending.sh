#!/bin/zsh
# Queue every ISO under /Volumes/DVD/DVDISO that has no Exported output yet
# into DVD Stash (same path as drag-and-drop). Idempotent: finished rips leave
# MP4s in Exported/, so re-running only queues what's still pending.
#
# Usage: ./queue-pending.sh [-n] [library-root]
#   -n  dry run: list pending ISOs, don't open the app

setopt null_glob

APP="${0:A:h}/DVDtoMP4/build/DVD Stash.app"
DRY=0
[[ "$1" == "-n" ]] && { DRY=1; shift; }
ROOT="${1:-/Volumes/DVD/DVDISO}"

# Project root for a source path: hop out of a Source/ folder
# (organize-dvd-collection layout). Rips land in <project>/Scenes;
# Exported/ next to the source is the legacy done-marker.
proj_of() { case "${1:t}" in Source|Sources|source) echo "${1:h}" ;; *) echo "$1" ;; esac }

typeset -a pending
for iso in "${(f)$(find "$ROOT" -maxdepth 3 -iname '*.iso' ! -name '._*' ! -path '*/@eaDir/*' | sort)}"; do
    [[ -f "$iso" ]] || continue
    dir="${iso:h}" base="${${iso:t}%.*}"
    proj=$(proj_of "$dir")
    done_files=("$proj/Scenes/$base"*.mp4(N) "$dir/Exported/$base"*.mp4(N))
    (( ${#done_files} )) && continue
    pending+=("$iso")
done

# DVD folders holding a bare VIDEO_TS (no ISO alongside — those are queued above).
# The app names their rips after the parent folder.
for vts in "${(f)$(find "$ROOT" -maxdepth 3 -type d -name 'VIDEO_TS' ! -path '*/@eaDir/*' | sort)}"; do
    [[ -d "$vts" ]] || continue
    dir="${vts:h}"
    isos=("$dir"/*.[iI][sS][oO](N))
    (( ${#isos} )) && continue
    proj=$(proj_of "$dir") name="${proj:t}"
    done_files=("$proj/Scenes/$name"*.mp4(N) "$dir/Exported/$name"*.mp4(N))
    (( ${#done_files} )) && continue
    pending+=("$vts")
done

echo "${#pending} disc(s) pending:"
for p in "${pending[@]}"; do
    [[ "${p:t}" == "VIDEO_TS" ]] && echo "  ${p:h:t} (VIDEO_TS)" || echo "  ${p:t}"
done
(( DRY )) && exit 0
(( ${#pending} )) || exit 0
open -a "$APP" "${pending[@]}"
