#!/bin/bash
# contactsheet — 4x4 timestamped contact sheet, same layout as the macOS AppKit
# tool (tools/ContactSheet.swift): dark header band with title / video / audio /
# size lines, 480px cells with 6px gutters, bold timestamp bottom-right of each
# cell. Linux ffmpeg ships with drawtext (the whole reason the Mac needed an
# AppKit tool is that its ffmpeg build lacks it), so this is pure ffmpeg.
#
# Usage: contactsheet <video> [output.jpg]
#   default output: <video-dir>/<video-stem> - contact.jpg
set -uo pipefail

VIDEO="${1:?usage: contactsheet <video> [output.jpg]}"
stem=$(basename "$VIDEO"); stem="${stem%.*}"
OUT="${2:-$(dirname "$VIDEO")/$stem - contact.jpg}"
FONT="${FONT:-/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf}"
FONTB="${FONTB:-/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf}"

FP() { ffprobe -v error "$@" "$VIDEO"; }

dur=$(FP -show_entries format=duration -of csv=p=0)
[[ "$dur" =~ ^[0-9] ]] || { echo "contactsheet: cannot read duration of $VIDEO" >&2; exit 1; }

hhmmss() { awk -v s="$1" 'BEGIN{t=int(s+0.5); printf "%d:%02d:%02d", t/3600, (t%3600)/60, t%60}'; }
human()  { awk -v b="$1" 'BEGIN{split("B KB MB GB TB",u," "); s=1; while(b>=1000&&s<5){b/=1000;s++}
                          printf (s==1)?"%d %s":"%.2f %s", b, u[s]}'; }
mbps()   { awk -v b="$1" 'BEGIN{if(b>=1000000) printf "%.1f Mb/s", b/1000000; else printf "%.0f kb/s", b/1000}'; }
bytes=$(stat -c%s "$VIDEO" 2>/dev/null || stat -f%z "$VIDEO")

# ---- probe fields into shell vars (v_*, a_*, f_*) --------------------------
probe_into() {  # $1 = prefix, rest = ffprobe args
    local prefix="$1"; shift
    local k v
    while IFS='=' read -r k v; do
        [[ -n "$k" ]] && printf -v "${prefix}_${k}" '%s' "$v"
    done < <(FP "$@" -of default=noprint_wrappers=1)
}
probe_into v -select_streams v:0 -show_entries \
    stream=codec_name,profile,width,height,r_frame_rate,bit_rate,display_aspect_ratio,pix_fmt
probe_into a -select_streams a:0 -show_entries stream=codec_name,channels,sample_rate,bit_rate
probe_into f -show_entries format=format_name,bit_rate

codec_display() {
    case "$1" in
        h264) echo "H.264" ;; hevc) echo "H.265" ;; mpeg2video) echo "MPEG-2" ;;
        mpeg4) echo "MPEG-4" ;; av1) echo "AV1" ;; vp9) echo "VP9" ;;
        *) echo "${1^^}" ;;
    esac
}

# Video line: "H.264 High  •  714x480 (119:90)  •  59.94 fps  •  2.8 Mb/s  •  yuv420p"
video_line="$(codec_display "${v_codec_name:-?}")${v_profile:+ $v_profile}"
res="${v_width:-?}x${v_height:-?}"
[[ -n "${v_display_aspect_ratio:-}" && "${v_display_aspect_ratio:-}" != "N/A" ]] && res+=" (${v_display_aspect_ratio})"
video_line+="  •  $res"
if [[ "${v_r_frame_rate:-}" == */* ]]; then
    fps=$(awk -F/ -v r="$v_r_frame_rate" 'BEGIN{split(r,p,"/"); if(p[2]>0) printf "%.2f fps", p[1]/p[2]}')
    [[ -n "$fps" ]] && video_line+="  •  $fps"
fi
rate="${v_bit_rate:-}"; [[ "$rate" =~ ^[0-9]+$ ]] || rate="${f_bit_rate:-}"
[[ "$rate" =~ ^[0-9]+$ ]] && video_line+="  •  $(mbps "$rate")"
[[ -n "${v_pix_fmt:-}" ]] && video_line+="  •  ${v_pix_fmt}"

# Audio line (optional): "AAC 2ch 48.0 kHz 192 kb/s"
audio_line=""
if [[ -n "${a_codec_name:-}" ]]; then
    audio_line="${a_codec_name^^}"
    [[ -n "${a_channels:-}" ]] && audio_line+=" ${a_channels}ch"
    [[ "${a_sample_rate:-}" =~ ^[0-9]+$ ]] && \
        audio_line+=" $(awk -v s="$a_sample_rate" 'BEGIN{printf "%.1f kHz", s/1000}')"
    [[ "${a_bit_rate:-}" =~ ^[0-9]+$ ]] && audio_line+=" $(mbps "$a_bit_rate")"
fi

container="${f_format_name%%,*}"
info_line="$(human "$bytes")    •    $(hhmmss "$dur")    •    ${container:-?}"

# ---- extract 16 stamped cells (fast input-seek, one per cell) --------------
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
cols=4 rows=4 count=16 cellw=480 pad=6

for (( i = 0; i < count; i++ )); do
    ts=$(awk -v d="$dur" -v i="$i" -v n="$count" 'BEGIN{printf "%.3f", d*(i+0.5)/n}')
    stamp=$(hhmmss "$ts")
    # Timestamp bottom-right with a shadow plate for legibility (colons escaped
    # for the drawtext parser).
    nice -n 15 ffmpeg -hide_banner -y -ss "$ts" -i "$VIDEO" -frames:v 1 \
        -vf "scale=${cellw}:-2,drawtext=fontfile=${FONTB}:text='${stamp//:/\\:}':fontsize=20:fontcolor=white:box=1:boxcolor=black@0.55:boxborderw=4:x=w-tw-8:y=h-th-6" \
        -q:v 3 "$(printf '%s/cell_%02d.png' "$tmp" "$i")" 2>/dev/null
    # Missing frame (e.g. unreadable tail) → dark placeholder so tile still works.
    if [[ ! -f "$(printf '%s/cell_%02d.png' "$tmp" "$i")" ]]; then
        ffmpeg -hide_banner -y -f lavfi -i "color=c=0x262626:s=${cellw}x360" -frames:v 1 \
            "$(printf '%s/cell_%02d.png' "$tmp" "$i")" 2>/dev/null
    fi
done

# ---- grid + header + stack -------------------------------------------------
nice -n 15 ffmpeg -hide_banner -y -i "$tmp/cell_%02d.png" \
    -filter_complex "tile=${cols}x${rows}:padding=${pad}:margin=${pad}:color=0x141414" \
    -frames:v 1 "$tmp/grid.png" 2>/dev/null \
    || { echo "contactsheet: tiling failed" >&2; exit 1; }

gridw=$(( cols * cellw + (cols + 1) * pad ))
headerh=108; [[ -n "$audio_line" ]] && headerh=132

# Arbitrary titles go through textfile= — no drawtext escaping to get wrong.
printf '%s' "$stem"       > "$tmp/l1.txt"
printf '%s' "$video_line" > "$tmp/l2.txt"
draw="drawtext=fontfile=${FONTB}:textfile=${tmp}/l1.txt:fontsize=26:fontcolor=white:x=16:y=12"
draw+=",drawtext=fontfile=${FONT}:textfile=${tmp}/l2.txt:fontsize=17:fontcolor=0xd1d1d1:x=16:y=50"
infoy=76
if [[ -n "$audio_line" ]]; then
    printf 'Audio: %s' "$audio_line" > "$tmp/l3.txt"
    draw+=",drawtext=fontfile=${FONT}:textfile=${tmp}/l3.txt:fontsize=16:fontcolor=0xb3b3b3:x=16:y=78"
    infoy=104
fi
printf '%s' "$info_line" > "$tmp/l4.txt"
draw+=",drawtext=fontfile=${FONT}:textfile=${tmp}/l4.txt:fontsize=16:fontcolor=0x999999:x=16:y=${infoy}"

nice -n 15 ffmpeg -hide_banner -y \
    -f lavfi -i "color=c=0x141414:s=${gridw}x${headerh}" \
    -i "$tmp/grid.png" \
    -filter_complex "[0:v]${draw}[hdr];[hdr][1:v]vstack" \
    -frames:v 1 -q:v 3 "$OUT" 2>/dev/null \
    || { echo "contactsheet: compose failed" >&2; exit 1; }

echo "$OUT"
