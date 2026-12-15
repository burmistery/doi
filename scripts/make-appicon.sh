#!/usr/bin/env bash
# Сборка иконки приложения Stead из scripts/appicon.svg.
#
# Результат:
#   App/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png — каталог
#     для Xcode (project.yml, ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon);
#   App/Resources/AppIcon{60x60@2x,60x60@3x,76x76@2x,83.5x83.5@2x}.png —
#     файлы для xtool-сборки, Info.plist ссылается на них через CFBundleIcons.
#
# PNG без альфы: фон залит полностью, iOS сам скругляет углы.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SVG="$ROOT/scripts/appicon.svg"
RES="$ROOT/App/Resources"
SET="$RES/Assets.xcassets/AppIcon.appiconset"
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

mkdir -p "$SET"
render_svg "$TMP/master.png"
resize_to 1024 "$SET/AppIcon-1024.png"
resize_to 120 "$RES/AppIcon60x60@2x.png"
resize_to 180 "$RES/AppIcon60x60@3x.png"
resize_to 152 "$RES/AppIcon76x76@2x.png"
resize_to 167 "$RES/AppIcon83.5x83.5@2x.png"

cat > "$SET/Contents.json" <<'EOF'
{
  "images" : [
    {
      "filename" : "AppIcon-1024.png",
      "idiom" : "universal",
      "platform" : "ios",
      "size" : "1024x1024"
    }
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
EOF

cat > "$RES/Assets.xcassets/Contents.json" <<'EOF'
{
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
EOF

echo "иконка собрана: $SET/AppIcon-1024.png"
