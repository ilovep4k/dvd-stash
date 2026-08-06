#!/bin/bash
# catalog — Linux port of catalog.sh (post-rip cataloguing).
# For each ripped title MP4 it produces: a contact sheet, scene clips split at
# chapter boundaries that open black (+ per-scene sheets), and — for photo-
# slideshow titles — extracted JPG stills. It also grabs the disc's menu
# screens (skipping the first-play legal warning).
#
# Differences from the macOS original, by design:
#   - settings come from env vars (CATALOGUE_*, see Dockerfile), not `defaults`
#   - menus are pulled out of the ISO with 7z (reads ISO9660/UDF) — no mount
#   - the contact sheet is drawn by `contactsheet` (ffmpeg drawtext), not AppKit
#
# Output layout follows the organize-dvd-collection convention: exported video
# lives in <Disc>/Scenes/ (legacy Exported/ is still read), imagery goes to
# <Disc>/Screens/:
#   <Disc>/
#     Source/ name.iso               (source, untouched)
#     Scenes/  <title>.mp4, <title> - Scene 01.mp4 ...
#     Screens/ <title> - contact.jpg, <title> - Scene 01 - contact.jpg,
#              Menus/ Menu 1.jpg ..., Photos/ Photo 001.jpg ...
#
# Idempotent: existing outputs are skipped, so re-running only fills gaps.
# Usage: catalog [-f] <disc-folder | library-root | ripped.mp4>
#   -f  force: regenerate even if outputs exist
set -uo pipefail
shopt -s nullglob

FF=ffmpeg
FP=ffprobe
FORCE=0
[[ "${1:-}" == "-f" ]] && { FORCE=1; shift; }
TARGET="${1:?usage: catalog [-f] <disc-folder|library-root|mp4>}"

# Stage toggles: env vars, all default ON; set to 0 to disable.
on() { local v; eval "v=\${$1:-1}"; [[ "$v" == "0" ]] && echo 0 || echo 1; }
DO_SHEETS=$(on CATALOGUE_CONTACT_SHEETS)
DO_SCENES=$(on CATALOGUE_SCENES)
DO_PHOTOS=$(on CATALOGUE_PHOTOS)
DO_MENUS=$(on CATALOGUE_MENUS)
DO_MENU_VIDEO=$(on CATALOGUE_MENU_VIDEO)
MENU_SECS="${CATALOGUE_MENU_SECONDS:-12}"
[[ "$MENU_SECS" =~ ^[0-9]+$ ]] || MENU_SECS=12

# ---- helpers ---------------------------------------------------------------

filesize() { stat -c%s "$1" 2>/dev/null || stat -f%z "$1"; }   # Linux | macOS
has_files() { compgen -G "$1" >/dev/null; }

# Grab the disc's real menus (VTS_xx_0.VOB) into Exported/Menus, skipping the
# VIDEO_TS.VOB first-play (legal warning). $1 = dir containing the VOBs, $2 = out.
grab_menus() {
    local vts="$1" out="$2" i=0
    [[ -d "$vts" ]] || return 0
    (( DO_MENUS )) || return 0
    (( ! FORCE )) && [[ -d "$out" ]] && has_files "$out/*.jpg" && return 0
    mkdir -p "$out"
    for vob in "$vts"/VTS_*_0.[vV][oO][bB]; do
        [[ -f "$vob" ]] || continue
        (( $(filesize "$vob") < 100000 )) && continue   # empty menu stub
        i=$((i+1))
        # Video first: a short clip of the (often animated/looping) menu.
        if (( DO_MENU_VIDEO )); then
            nice -n 15 $FF -hide_banner -y -t "$MENU_SECS" -i "$vob" \
                -c:v libx264 -preset veryfast -crf 20 -pix_fmt yuv420p -c:a aac -b:a 128k \
                -movflags +faststart "$out/Menu $i.mp4" 2>/dev/null
        fi
        # Still: try 2s in (settled), then fall back to frame 0 — menu loops are
        # often only a second or two, so a 3s seek would land past the end.
        nice -n 15 $FF -hide_banner -y -ss 2 -i "$vob" -frames:v 1 -vf "scale=720:-1" -q:v 2 \
            "$out/Menu $i.jpg" 2>/dev/null
        [[ -f "$out/Menu $i.jpg" ]] || nice -n 15 $FF -hide_banner -y -i "$vob" \
            -frames:v 1 -vf "scale=720:-1" -q:v 2 "$out/Menu $i.jpg" 2>/dev/null
    done
    (( i )) && echo "    menus: $i$( (( DO_MENU_VIDEO )) && echo ' (+video)')"
    return 0
}

# Is this title a photo slideshow? Sample frames; if very few are distinct
# relative to runtime, it's stills. Echoes "yes"/"no".
is_slideshow() {
    local mp4="$1"
    local dur
    dur=$($FP -v error -show_entries format=duration -of csv=p=0 "$mp4")
    [[ -z "$dur" || "$dur" == "N/A" ]] && { echo no; return; }
    local durI=${dur%.*}
    # Sample a bounded 90s window from ~30% in (NEVER decode the whole file — a
    # long motion title would take minutes). At 1fps a slideshow yields very few
    # distinct frames; motion yields ~one per second.
    local win=90; (( durI < win )) && win=$durI
    local start=$(( durI * 3 / 10 ))
    local tmp; tmp=$(mktemp -d)
    nice -n 15 $FF -hide_banner -y -ss "$start" -t "$win" -i "$mp4" \
        -vf "fps=1,mpdecimate=hi=64*40:lo=64*20:frac=0.4,setpts=N/FRAME_RATE/TB" \
        -q:v 5 -s 64x48 "$tmp/f_%05d.jpg" 2>/dev/null
    local kept=("$tmp"/*.jpg)
    rm -rf "$tmp"
    # slideshow if fewer than 1 distinct frame per 5s of the sampled window
    (( ${#kept[@]} * 5 < win )) && echo yes || echo no
}

extract_photos() {
    local mp4="$1" out="$2"   # out = <disc>/Screens/Photos
    (( ! FORCE )) && [[ -d "$out" ]] && has_files "$out/*.jpg" && return 0
    mkdir -p "$out"
    nice -n 15 $FF -hide_banner -y -i "$mp4" \
        -vf "mpdecimate=hi=64*48:lo=64*24:frac=0.5,setpts=N/FRAME_RATE/TB" -q:v 2 \
        "$out/Photo %03d.jpg" 2>/dev/null
    local shots=("$out"/*.jpg)
    echo "    photos: ${#shots[@]}"
}

# Split a chaptered title into scenes. Scene boundaries = chapter 1 plus every
# chapter whose first 0.5s is black (fades land on chapter marks on authored
# DVDs). Lossless -c copy. Scene clips land NEXT TO the title mp4 (both live in
# Scenes/); their contact sheets go to Screens/. $1 = mp4, $2 = screens dir.
split_scenes() {
    local mp4="$1" screens="$2"
    local dir; dir=$(dirname "$mp4")
    local starts_csv
    mapfile -t starts_csv < <($FP -v error -show_chapters -of csv "$mp4" 2>/dev/null | cut -d, -f5)
    (( ${#starts_csv[@]} == 0 )) && { echo "    scenes: no chapters, skipped"; return 0; }
    local probe; probe=$(basename "$mp4"); probe="${probe%.*}"
    (( ! FORCE )) && has_files "$dir/$probe - Scene *.mp4" && return 0
    mkdir -p "$screens"

    # Determine scene-start chapter timestamps.
    local scene_starts=("${starts_csv[0]}")   # chapter 1 always starts a scene
    local st black
    for st in "${starts_csv[@]:1}"; do
        black=$(nice -n 15 $FF -hide_banner -ss "$st" -i "$mp4" -t 0.5 \
            -vf "blackdetect=d=0.1:pix_th=0.12" -an -f null - 2>&1 | grep -c black_start)
        (( black > 0 )) && scene_starts+=("$st")
    done

    local total base n=0
    total=$($FP -v error -show_entries format=duration -of csv=p=0 "$mp4")
    base=$(basename "$mp4"); base="${base%.*}"
    local cnt=${#scene_starts[@]} i ss to scene
    for (( i = 0; i < cnt; i++ )); do
        n=$((n+1))
        ss="${scene_starts[$i]}"
        if (( i + 1 < cnt )); then to="${scene_starts[$((i+1))]}"; else to="$total"; fi
        scene=$(printf "%s - Scene %02d.mp4" "$base" "$n")
        nice -n 15 $FF -hide_banner -y -ss "$ss" -to "$to" -i "$mp4" -c copy -map 0 \
            "$dir/$scene" 2>/dev/null
        contactsheet "$dir/$scene" "$screens/${scene%.mp4} - contact.jpg" >/dev/null 2>&1
    done
    echo "    scenes: $n"
}

# ---- per-title + per-disc drivers ------------------------------------------

catalog_title() {
    local mp4="$1" screens="$2"
    local name; name=$(basename "$mp4")
    [[ "$name" == *" - Scene "* ]] && return 0   # don't recurse into scene clips
    echo "  title: $name"
    local base="${name%.*}"
    local sheet="$screens/$base - contact.jpg"
    if (( DO_SHEETS )) && { (( FORCE )) || [[ ! -f "$sheet" ]]; }; then
        mkdir -p "$screens"
        contactsheet "$mp4" "$sheet" >/dev/null 2>&1 && echo "    contact sheet ✓"
    fi
    if (( DO_PHOTOS )) && [[ $(is_slideshow "$mp4") == yes ]]; then
        extract_photos "$mp4" "$screens/Photos"
    elif (( DO_SCENES )); then
        split_scenes "$mp4" "$screens"
    fi
}

catalog_disc() {
    local disc="$1"
    local screens="$disc/Screens"
    # Exported/ is the pre-Scenes legacy layout; both are catalogued.
    local dirs=() d
    for d in "$disc/Scenes" "$disc/Exported"; do [[ -d "$d" ]] && dirs+=("$d"); done
    (( ${#dirs[@]} )) || return 0
    echo "disc: $(basename "$disc")"
    # Menus: from a VIDEO_TS folder directly, else pull the menu VOBs straight
    # out of the ISO (root or Source/) with 7z (ISO9660/UDF) — no mount needed.
    local vts
    vts=$(find "$disc" -maxdepth 2 -type d -name VIDEO_TS ! -path "*@eaDir*" 2>/dev/null | head -1)
    if [[ -n "$vts" ]]; then
        grab_menus "$vts" "$screens/Menus"
    else
        local isos=("$disc"/*.[iI][sS][oO] "$disc"/[Ss]ource*/*.[iI][sS][oO])
        if (( ${#isos[@]} )) && { (( FORCE )) || [[ ! -d "$screens/Menus" ]]; }; then
            local tmp; tmp=$(mktemp -d)
            7z e -aoa -o"$tmp" "${isos[0]}" 'VIDEO_TS/VTS_*_0.VOB' >/dev/null 2>&1
            grab_menus "$tmp" "$screens/Menus"
            rm -rf "$tmp"
        fi
    fi
    local mp4
    for d in "${dirs[@]}"; do
        for mp4 in "$d"/*.mp4; do catalog_title "$mp4" "$screens"; done
    done
}

# ---- dispatch --------------------------------------------------------------

shopt -s nocasematch
if [[ -f "$TARGET" && "$TARGET" == *.mp4 ]]; then
    shopt -u nocasematch
    # Screens/ sits beside Scenes//Exported/; for a stray mp4, next to it.
    dir=$(dirname "$TARGET")
    case "$(basename "$dir")" in
        Scenes|Exported) screens="$(dirname "$dir")/Screens" ;;
        *)               screens="$dir/Screens" ;;
    esac
    catalog_title "$TARGET" "$screens"
elif [[ -d "$TARGET/Scenes" || -d "$TARGET/Exported" ]]; then
    shopt -u nocasematch
    catalog_disc "$TARGET"
else
    shopt -u nocasematch
    # library root: every disc folder that has a Scenes/ (or legacy Exported/)
    while IFS= read -r d; do
        echo "$(dirname "$d")"
    done < <(find "$TARGET" -maxdepth 3 -type d \( -name Exported -o -name Scenes \) ! -path "*@eaDir*") \
        | sort -u | while IFS= read -r disc; do catalog_disc "$disc"; done
fi
