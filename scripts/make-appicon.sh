#!/usr/bin/env bash
# Сборка иконок приложения Stead из SVG.
#
# Основная — scripts/appicon.svg; альтернативные — docs/design/app-icons/
# SteadDark.svg, SteadLight.svg, SteadNeon.svg, SteadFirst.svg. Пишет непрозрачные PNG
# (8-bit RGB, без альфы — iOS скругляет углы сам) в App/Resources:
#   AppIcon60x60@2x.png, AppIcon60x60@3x.png,
#   AppIcon76x76@2x.png, AppIcon83.5x83.5@2x.png
# и для каждого варианта <Name>:
#   <Name>60x60@2x.png, <Name>60x60@3x.png,
#   <Name>76x76@2x.png, <Name>83.5x83.5@2x.png
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SVG="$ROOT/scripts/appicon.svg"
ALT_DIR="$ROOT/docs/design/app-icons"
RES="${STEAD_APPICON_OUT:-$ROOT/App/Resources}"
TMP="$(mktemp -d -t stead-appicon-XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

render_svg() {
    local svg="$1" bg="$2" out="$3"
    if command -v rsvg-convert >/dev/null 2>&1; then
        rsvg-convert -w 1024 -h 1024 -a -b "$bg" "$svg" -o "$out"
    elif command -v inkscape >/dev/null 2>&1; then
        inkscape "$svg" --export-type=png --export-filename="$out" \
            --export-width=1024 --export-height=1024 >/dev/null 2>&1
    elif command -v magick >/dev/null 2>&1; then
        magick -background "$bg" -density 96 "$svg" -resize 1024x1024! \
            -alpha off "PNG24:$out"
    elif command -v convert >/dev/null 2>&1; then
        convert -background "$bg" -density 96 "$svg" -resize 1024x1024! \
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

emit_icon() {
    local prefix="$1" svg="$2" bg="$3"
    [ -f "$svg" ] || { echo "нет SVG для иконки: $svg" >&2; exit 1; }
    render_svg "$svg" "$bg" "$TMP/master.png"
    resize_to 120 "$RES/${prefix}60x60@2x.png"
    resize_to 180 "$RES/${prefix}60x60@3x.png"
    resize_to 152 "$RES/${prefix}76x76@2x.png"
    resize_to 167 "$RES/${prefix}83.5x83.5@2x.png"
}

mkdir -p "$RES"
emit_icon "AppIcon" "$SVG" "#0EA5E9"
emit_icon "SteadDark" "$ALT_DIR/SteadDark.svg" "#111827"
emit_icon "SteadLight" "$ALT_DIR/SteadLight.svg" "#FFFFFF"
emit_icon "SteadNeon" "$ALT_DIR/SteadNeon.svg" "#1B0338"
emit_icon "SteadFirst" "$ALT_DIR/SteadFirst.svg" "#0A0715"

echo "иконки собраны: $RES"
