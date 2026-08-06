#!/bin/bash
# entrypoint — dispatch to the pipeline tools, plus the `queue` batch loop
# (the Linux port of queue-pending.sh: find discs with no Exported output,
# rip each, then catalogue best-effort).
#
# Usage:
#   entrypoint queue [-n] [library-root]     # default command; -n = dry run
#   entrypoint rip <disc.iso | VIDEO_TS dir | DVD folder>
#   entrypoint catalog [-f] <disc | library-root | mp4>
#   entrypoint sheet <video> [out.jpg]
#   entrypoint scene-starts <ripped.mp4>
#   entrypoint bash                          # poke around
set -uo pipefail

cmd="${1:-queue}"; shift || true

case "$cmd" in
rip)          exec rip "$@" ;;
catalog)      exec catalog "$@" ;;
sheet)        exec contactsheet "$@" ;;
scene-starts) exec scene-starts "$@" ;;
bash|sh)      exec bash "$@" ;;
queue)
    DRY=0
    [[ "${1:-}" == "-n" ]] && { DRY=1; shift; }
    ROOT="${1:-/library}"
    [[ -d "$ROOT" ]] || { echo "queue: no such directory: $ROOT (mount your library at /library)" >&2; exit 1; }

    # Project root for a source path: hop out of a Source/ folder
    # (organize-dvd-collection layout). Rips land in <project>/Scenes;
    # Exported/ next to the source is the legacy done-marker.
    proj_of() {
        local d="$1"
        case "$(basename "$d")" in Source|Sources|source) dirname "$d" ;; *) echo "$d" ;; esac
    }
    pending=()
    # ISOs with no ripped output yet.
    while IFS= read -r iso; do
        dir=$(dirname "$iso"); base=$(basename "$iso"); base="${base%.*}"
        proj=$(proj_of "$dir")
        compgen -G "$proj/Scenes/$base*.mp4" >/dev/null && continue
        compgen -G "$dir/Exported/$base*.mp4" >/dev/null && continue
        pending+=("$iso")
    done < <(find "$ROOT" -maxdepth 3 -iname '*.iso' ! -name '._*' ! -path '*/@eaDir/*' | sort)
    # Bare VIDEO_TS folders (no ISO alongside — those are queued above).
    while IFS= read -r vts; do
        dir=$(dirname "$vts")
        compgen -G "$dir/*.[iI][sS][oO]" >/dev/null && continue
        proj=$(proj_of "$dir"); name=$(basename "$proj")
        compgen -G "$proj/Scenes/$name*.mp4" >/dev/null && continue
        compgen -G "$dir/Exported/$name*.mp4" >/dev/null && continue
        pending+=("$vts")
    done < <(find "$ROOT" -maxdepth 3 -type d -name VIDEO_TS ! -path '*/@eaDir/*' | sort)

    echo "${#pending[@]} disc(s) pending:"
    for p in "${pending[@]}"; do
        [[ "$(basename "$p")" == "VIDEO_TS" ]] \
            && echo "  $(basename "$(dirname "$p")") (VIDEO_TS)" \
            || echo "  $(basename "$p")"
    done
    (( DRY )) && exit 0

    fail=0
    for p in "${pending[@]}"; do
        if rip "$p"; then
            # Catalogue is best-effort — a catalogue failure never fails the rip.
            disc=$(proj_of "$(dirname "$p")")
            catalog "$disc" || echo "catalog failed for $disc (rip is fine)" >&2
        else
            echo "rip FAILED: $p" >&2
            fail=1
        fi
    done
    exit "$fail"
    ;;
*)
    echo "unknown command: $cmd (rip|catalog|sheet|scene-starts|queue|bash)" >&2
    exit 2
    ;;
esac
