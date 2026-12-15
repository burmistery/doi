#!/usr/bin/env bash
# Сборка иконки приложения Stead из scripts/appicon.svg.
#
# Пишет PNG без альфы (iOS скругляет углы сам) в App/Resources:
#   AppIcon60x60@2x.png, AppIcon60x60@3x.png,
#   AppIcon76x76@2x.png, AppIcon83.5x83.5@2x.png
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SVG="$ROOT/scripts/appicon.svg"
RES="$ROOT/App/Resources"
TMP="$(mktemp -d -t stead-appicon-XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

render_svg() {
    local out="$1"
    if command -v rsvg-convert >/dev/null 2>&1; then
        rsvg-convert -w 1024 -h 1024 -a -b "#0EA5E9" "$SVG" -o "$out"
    elif command -v inkscape >/dev/null 2>&1; then
        inkscape "$SVG" --export-type=png --export-filename="$out" \
            --export-width=1024 --export-height=1024 >/dev/null 2>&1
    elif command -v magick >/dev/null 2>&1; then
        magick -background "#0EA5E9" -density 96 "$SVG" -resize 1024x1024! \
            -alpha off "PNG24:$out"
    elif command -v convert >/dev/null 2>&1; then
        convert -background "#0EA5E9" -density 96 "$SVG" -resize 1024x1024! \
            -alpha off "PNG24:$out"
    else
        echo "нужен rsvg-convert, inkscape или ImageMagick (magick/convert)" >&2
        exit 1
    fi
}

resize_to() {
    local size="$1" out="$2"
    if command -v magick >/dev/null 2>&1; then
        magick "$TMP/master.png" -resize "${size}x${size}" -alpha off "PNG24:$out"
    else
        convert "$TMP/master.png" -resize "${size}x${size}" -alpha off "PNG24:$out"
    fi
}

mkdir -p "$RES"
render_svg "$TMP/master.png"
resize_to 120 "$RES/AppIcon60x60@2x.png"
resize_to 180 "$RES/AppIcon60x60@3x.png"
resize_to 152 "$RES/AppIcon76x76@2x.png"
resize_to 167 "$RES/AppIcon83.5x83.5@2x.png"

echo "иконка собрана: $RES"
