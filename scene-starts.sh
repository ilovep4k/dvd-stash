#!/bin/zsh
# Chapter-start blackness probe: a chapter whose first ~0.6s is black marks the
# start of a new scene (fades land on chapter boundaries on authored DVDs).
# Usage: ./scene-starts.sh <ripped.mp4>
set -euo pipefail
F="$1"
FF=/opt/homebrew/bin/ffmpeg; FP=/opt/homebrew/bin/ffprobe

echo "chapter,start_sec,opens_black"
$FP -v error -show_chapters -of csv "$F" | while IFS=, read -r _ idx _ _ start _ _ _; do
    # -nostdin: ffmpeg must not eat the loop's stdin (it swallows the next CSV row)
    black=$($FF -nostdin -hide_banner -ss "$start" -i "$F" -t 0.6 \
        -vf "blackdetect=d=0.1:pix_th=0.12" -an -f null - 2>&1 \
        | grep -c black_start || true)
    echo "$((idx+1)),$start,$([[ $black -gt 0 ]] && echo YES || echo no)"
done
