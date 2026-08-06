#!/bin/bash
# rip — Linux port of the app's runHandBrakePipeline (ConversionViewModel.swift).
# HandBrakeCLI scans the original (CSS-encrypted) ISO or VIDEO_TS directly — no
# mount, no decrypted intermediates — then encodes every title >= MIN_TITLE_SECONDS
# with the imported preset. Chapter markers (-m) land in the MP4s so the scene
# marker editor / catalog can split on them. Output naming matches the app:
#   single title:  <name>.mp4
#   multi title:   <name> - Title NN.mp4
# Rips land in <disc>/Exported next to the source. Idempotent: existing outputs skip.
#
# Usage: rip <disc.iso | VIDEO_TS dir | DVD folder>
set -uo pipefail

SRC="${1:?usage: rip <disc.iso | VIDEO_TS dir | DVD folder>}"
PRESET_FILE="${PRESET_FILE:-/app/handbrake/UserPresets.json}"
PRESET_NAME="${PRESET_NAME:-DVD TO MP4 final}"
MIN_TITLE_SECONDS="${MIN_TITLE_SECONDS:-30}"
FAST_DEINTERLACE="${FAST_DEINTERLACE:-1}"
# Hardware/alternate encoder override, e.g. nvenc_h264 (NVIDIA), qsv_h264
# (Intel), vt_h264 (Apple, native only). Empty = the preset's x264 (best
# quality-per-bit for DVD-res archival; hardware encoders trade quality for
# speed). Requires a HandBrake build with that encoder compiled in.
VIDEO_ENCODER="${VIDEO_ENCODER:-}"
# Raw extra HandBrakeCLI args appended last (escape hatch), e.g. "--quality 20".
HB_EXTRA_ARGS="${HB_EXTRA_ARGS:-}"

[[ -f "$PRESET_FILE" ]] || { echo "rip: preset file not found: $PRESET_FILE" >&2; exit 1; }
[[ -e "$SRC" ]] || { echo "rip: no such input: $SRC" >&2; exit 1; }

# Project root + rip name: ISO → filename stem; VIDEO_TS dir → parent folder;
# DVD folder → its own name. A Source/ folder holding the disc image is the
# organize-dvd-collection layout — the project root is its parent, and exported
# video goes to <project>/Scenes (Screens/ holds imagery, covers stay at root).
base=$(basename "$SRC")
if [[ -d "$SRC" && "$base" == "VIDEO_TS" ]]; then
    root=$(dirname "$SRC")
elif [[ -d "$SRC" ]]; then
    root="$SRC"
else
    root=$(dirname "$SRC")
fi
case "$(basename "$root")" in Source|Sources|source) root=$(dirname "$root") ;; esac
if [[ -f "$SRC" ]]; then name="${base%.*}"; else name=$(basename "$root"); fi
out="$root/Scenes"
mkdir -p "$out"

echo "rip: $name"
echo "  scanning..."
scan=$(nice -n 15 HandBrakeCLI --json -i "$SRC" --scan -t 0 2>/dev/null \
    | sed -n '/^JSON Title Set:/,$p' | sed '1s/^JSON Title Set: *//')
[[ -n "$scan" ]] || { echo "rip: scan produced no title set for $SRC" >&2; exit 1; }

# One line per title: "<index>\t<seconds>\t<chapters>", filtered to >= MIN.
mapfile -t titles < <(jq -r --argjson min "$MIN_TITLE_SECONDS" '
    .TitleList[]
    | select((.Duration.Hours*3600 + .Duration.Minutes*60 + .Duration.Seconds) >= $min)
    | "\(.Index)\t\(.Duration.Hours*3600 + .Duration.Minutes*60 + .Duration.Seconds)\t\(.ChapterList | length)"
' <<<"$scan")
count=${#titles[@]}
(( count )) || { echo "rip: no titles longer than ${MIN_TITLE_SECONDS}s" >&2; exit 1; }

echo "  found $count title(s):"
for t in "${titles[@]}"; do
    IFS=$'\t' read -r idx secs chaps <<<"$t"
    echo "    Title $idx: $((secs / 60))m$((secs % 60))s, $chaps chapter(s)"
done

echo "  encoding with preset \"$PRESET_NAME\" (single pass, CFR)"
for t in "${titles[@]}"; do
    IFS=$'\t' read -r idx secs chaps <<<"$t"
    if (( count == 1 )); then
        outname="$name.mp4"
    else
        outname=$(printf '%s - Title %02d.mp4' "$name" "$idx")
    fi
    if [[ -f "$out/$outname" ]]; then
        echo "  skip (exists): $outname"
        continue
    fi

    args=(--preset-import-file "$PRESET_FILE" -Z "$PRESET_NAME"
          -i "$SRC" -t "$idx" -m
          # CFR + single pass: same corrections the app applies to the preset —
          # PFR drops single frames where comb-detect flags progressive (stutter),
          # and multi-pass is moot in constant-quality mode.
          --cfr --no-multi-pass)
    # bwdif bob instead of the preset's eedi2bob decomb: ~10x faster for a
    # small sharpness cost. Set FAST_DEINTERLACE=0 for the preset's own filter.
    (( FAST_DEINTERLACE )) && args+=(--bwdif=bob)
    [[ -n "$VIDEO_ENCODER" ]] && args+=(-e "$VIDEO_ENCODER")
    # shellcheck disable=SC2206 — word-splitting is the point of an escape hatch
    [[ -n "$HB_EXTRA_ARGS" ]] && args+=($HB_EXTRA_ARGS)

    # Encode to a hidden temp name (still .mp4 so HandBrake muxes normally; the
    # leading dot keeps it out of the queue's and catalog's *.mp4 globs) so a
    # killed container never leaves a file that looks like a finished rip.
    # The [[ -s ]] check matters: HandBrakeCLI exits 0 even on argument errors,
    # so the exit code alone cannot be trusted.
    if nice -n 15 HandBrakeCLI "${args[@]}" -o "$out/.part.$outname" 2> >(tail -c 800 >&2) \
       && [[ -s "$out/.part.$outname" ]]; then
        mv "$out/.part.$outname" "$out/$outname"
        echo "  wrote: $outname"
    else
        rm -f "$out/.part.$outname"
        echo "rip: encode failed for title $idx of $name" >&2
        exit 1
    fi
done
