#!/bin/zsh
# catalog.sh — post-rip cataloguing for a disc (or a whole library root).
# For each ripped title MP4 it produces: a contact sheet, scene clips split at
# chapter boundaries that open black (+ per-scene sheets), and — for photo-
# slideshow titles — extracted JPG stills. It also grabs the disc's menu
# screens (skipping the first-play legal warning).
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
# Usage: ./catalog.sh [-f] <disc-folder | library-root | ripped.mp4>
#   -f  force: regenerate even if outputs exist
set -uo pipefail
setopt null_glob

HERE=${0:A:h}
SHEET="$HERE/DVDtoMP4/build/contactsheet"
FF=/opt/homebrew/bin/ffmpeg
FP=/opt/homebrew/bin/ffprobe
FORCE=0
[[ "${1:-}" == "-f" ]] && { FORCE=1; shift; }
TARGET="${1:?usage: catalog.sh [-f] <disc-folder|library-root|mp4>}"

# Stage toggles read from the app's own settings (one source of truth: the same
# UserDefaults the app writes). All default ON; set to 0 to disable, e.g.
#   defaults write com.dvd2mp4.DVDtoMP4 cataloguePhotos -int 0
BID=com.dvd2mp4.DVDtoMP4
on() { local v=$(defaults read "$BID" "$1" 2>/dev/null); [[ "$v" == "0" ]] && echo 0 || echo 1; }
DO_SHEETS=$(on catalogueContactSheets)
DO_SCENES=$(on catalogueScenes)
DO_PHOTOS=$(on cataloguePhotos)
DO_MENUS=$(on catalogueMenus)
DO_MENU_VIDEO=$(on catalogueMenuVideo)
MENU_SECS=$(defaults read "$BID" catalogueMenuSeconds 2>/dev/null); [[ "$MENU_SECS" == <-> ]] || MENU_SECS=12

[[ -x "$SHEET" ]] || { echo "build the contactsheet tool first: (cd DVDtoMP4 && ./build-clt.sh)"; exit 1; }

# ---- helpers ---------------------------------------------------------------

# Grab the disc's real menus (VTS_xx_0.VOB) into Exported/Menus, skipping the
# VIDEO_TS.VOB first-play (legal warning). $1 = VIDEO_TS dir, $2 = out dir.
grab_menus() {
    local vts="$1" out="$2" i=0
    [[ -d "$vts" ]] || return
    (( DO_MENUS )) || return
    (( ! FORCE )) && [[ -d "$out" && -n "$out"/*.jpg(N) ]] && return
    mkdir -p "$out"
    for vob in "$vts"/VTS_*_0.[vV][oO][bB]; do
        [[ -f "$vob" ]] || continue
        (( $(stat -f%z "$vob") < 100000 )) && continue   # empty menu stub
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
}

# Is this title a photo slideshow? Sample frames; if very few are distinct
# relative to runtime, it's stills. Echoes "yes"/"no".
is_slideshow() {
    local mp4="$1"
    local dur=$($FP -v error -show_entries format=duration -of csv=p=0 "$mp4")
    [[ -z "$dur" || "$dur" == "N/A" ]] && { echo no; return; }
    local durI=${dur%.*}
    # Sample a bounded 90s window from ~30% in (NEVER decode the whole file — a
    # long motion title would take minutes). At 1fps a slideshow yields very few
    # distinct frames; motion yields ~one per second.
    local win=90; (( durI < win )) && win=$durI
    local start=$(( durI * 3 / 10 ))
    local tmp=$(mktemp -d)
    nice -n 15 $FF -hide_banner -y -ss "$start" -t "$win" -i "$mp4" \
        -vf "fps=1,mpdecimate=hi=64*40:lo=64*20:frac=0.4,setpts=N/FRAME_RATE/TB" \
        -q:v 5 -s 64x48 "$tmp/f_%05d.jpg" 2>/dev/null
    local kept=$(ls "$tmp"/*.jpg(N) | wc -l | tr -d ' ')
    rm -rf "$tmp"
    # slideshow if fewer than 1 distinct frame per 5s of the sampled window
    (( kept * 5 < win )) && echo yes || echo no
}

extract_photos() {
    local mp4="$1" out="$2"
    (( ! FORCE )) && [[ -d "$out" && -n "$out"/*.jpg(N) ]] && return
    mkdir -p "$out"
    nice -n 15 $FF -hide_banner -y -i "$mp4" \
        -vf "mpdecimate=hi=64*48:lo=64*24:frac=0.5,setpts=N/FRAME_RATE/TB" -q:v 2 \
        "$out/Photo %03d.jpg" 2>/dev/null
    echo "    photos: $(ls "$out"/*.jpg(N) | wc -l | tr -d ' ')"
}

# Split a chaptered title into scenes. Scene boundaries = chapter 1 plus every
# chapter whose first 0.5s is black (fades land on chapter marks on authored
# DVDs). Lossless -c copy. Scene clips land NEXT TO the title mp4 (both live in
# Scenes/); their contact sheets go to Screens/. $1 = mp4, $2 = screens dir.
split_scenes() {
    local mp4="$1" screens="$2"
    local dir="${mp4:h}"
    local -a starts_csv
    starts_csv=("${(@f)$($FP -v error -show_chapters -of csv "$mp4" 2>/dev/null | cut -d, -f5)}")
    (( ${#starts_csv} == 0 )) && { echo "    scenes: no chapters, skipped"; return; }
    local probe="${mp4:t:r}"
    local -a already; already=("$dir/$probe - Scene "*.mp4(N))
    (( ! FORCE )) && (( ${#already} )) && return
    mkdir -p "$screens"

    # Determine scene-start chapter timestamps.
    local -a scene_starts
    scene_starts=("${starts_csv[1]}")   # chapter 1 always starts a scene
    for st in "${starts_csv[@]:1}"; do
        local black=$(nice -n 15 $FF -hide_banner -ss "$st" -i "$mp4" -t 0.5 \
            -vf "blackdetect=d=0.1:pix_th=0.12" -an -f null - 2>&1 | grep -c black_start)
        (( black > 0 )) && scene_starts+=("$st")
    done

    local total=$($FP -v error -show_entries format=duration -of csv=p=0 "$mp4")
    local base="${mp4:t:r}" n=0
    local cnt=${#scene_starts}
    for i in {1..$cnt}; do
        n=$((n+1))
        local ss="${scene_starts[$i]}"
        local to
        if (( i < cnt )); then to="${scene_starts[$((i+1))]}"; else to="$total"; fi
        local scene=$(printf "%s - Scene %02d.mp4" "$base" "$n")
        nice -n 15 $FF -hide_banner -y -ss "$ss" -to "$to" -i "$mp4" -c copy -map 0 \
            "$dir/$scene" 2>/dev/null
        "$SHEET" "$dir/$scene" "$screens/${scene:r} - contact.jpg" >/dev/null 2>&1
    done
    echo "    scenes: $n"
}

# ---- per-title + per-disc drivers ------------------------------------------

catalog_title() {
    local mp4="$1" screens="$2"
    [[ "${mp4:t}" == *" - Scene "* ]] && return   # don't recurse into scene clips
    echo "  title: ${mp4:t}"
    local base="${mp4:t:r}"
    local sheet="$screens/$base - contact.jpg"
    if (( DO_SHEETS )) && { (( FORCE )) || [[ ! -f "$sheet" ]]; }; then
        mkdir -p "$screens"
        "$SHEET" "$mp4" "$sheet" >/dev/null 2>&1 && echo "    contact sheet ✓"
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
    local -a dirs
    local d
    for d in "$disc/Scenes" "$disc/Exported"; do [[ -d "$d" ]] && dirs+=("$d"); done
    (( ${#dirs} )) || return
    echo "disc: ${disc:t}"
    # Menus: from a VIDEO_TS folder directly, else mount the ISO (root or Source/).
    local vts=$(find "$disc" -maxdepth 2 -type d -name VIDEO_TS ! -path "*@eaDir*" 2>/dev/null | head -1)
    if [[ -n "$vts" ]]; then
        grab_menus "$vts" "$screens/Menus"
    else
        local iso=("$disc"/*.[iI][sS][oO](N) "$disc"/[Ss]ource*/*.[iI][sS][oO](N))
        if (( ${#iso} )) && { (( FORCE )) || [[ ! -d "$screens/Menus" ]]; }; then
            local mnt=$(hdiutil attach -nobrowse -readonly -mountrandom /tmp "${iso[1]}" 2>/dev/null | grep -o '/tmp/[^ ]*' | head -1)
            if [[ -n "$mnt" ]]; then
                local mvts=$(find "$mnt" -type d -name VIDEO_TS 2>/dev/null | head -1)
                [[ -n "$mvts" ]] && grab_menus "$mvts" "$screens/Menus"
                hdiutil detach "$mnt" >/dev/null 2>&1
            fi
        fi
    fi
    for d in "${dirs[@]}"; do
        for mp4 in "$d"/*.mp4; do catalog_title "$mp4" "$screens"; done
    done
}

# ---- dispatch --------------------------------------------------------------

if [[ -f "$TARGET" && "${TARGET:e:l}" == mp4 ]]; then
    # Screens/ sits beside Scenes//Exported/; for a stray mp4, next to it.
    case "${TARGET:h:t}" in
        Scenes|Exported) screens="${TARGET:h:h}/Screens" ;;
        *)               screens="${TARGET:h}/Screens" ;;
    esac
    catalog_title "$TARGET" "$screens"
elif [[ -d "$TARGET/Scenes" || -d "$TARGET/Exported" ]]; then
    catalog_disc "$TARGET"
else
    # library root: every disc folder that has a Scenes/ (or legacy Exported/)
    for disc in "${(@f)$(find "$TARGET" -maxdepth 3 -type d \( -name Exported -o -name Scenes \) ! -path "*@eaDir*" | sed 's|/[^/]*$||' | sort -u)}"; do
        catalog_disc "$disc"
    done
fi
