#!/usr/bin/env bash
# Генерирует сведения о сборке до компиляции приложения.
#
#   ./scripts/gen-build-info.sh                 собрать сведения и ресурсы
#   ./scripts/gen-build-info.sh --banner FILE   строка «Stead 0.5 (214) @ abc1234»
#
# Что пишет (всё, кроме шаблона Info.template.plist, — артефакты сборки и в git
# не попадают):
#   App/Resources/build-info.json   версия, номер сборки, sha, дата, ветка, Alpine
#   App/Support/Info.plist          из Info.template.plist с версией и сборкой
#   dist/build-number               счётчик: +1 на каждую пересборку
#
# Версия продукта — MARKETING_VERSION из project.yml (меняется руками при
# значимых изменениях). Номер сборки растёт сам: каждый запуск скрипта, даже на
# том же коммите, получает следующее число. Счётчик лежит в dist/ (gitignored),
# начальное значение — число коммитов HEAD, поэтому номера не прыгают назад при
# переходе на новую ветку.
#
# Версия Alpine берётся из отметки гостевого образа (guest.img.stamp, строку
# «alpine: …» пишет scripts/prepare-guest.sh из /etc/alpine-release).
#
# Переменные для тестов: STEAD_ROOT, STEAD_BUILD_NUMBER_FILE,
# STEAD_BUILD_INFO_OUT, STEAD_INFO_TEMPLATE, STEAD_INFO_OUT, STEAD_GUEST_STAMP.
set -euo pipefail

ROOT="${STEAD_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
INFO_TEMPLATE="${STEAD_INFO_TEMPLATE:-$ROOT/App/Support/Info.template.plist}"
INFO_OUT="${STEAD_INFO_OUT:-$ROOT/App/Support/Info.plist}"
BUILD_INFO_OUT="${STEAD_BUILD_INFO_OUT:-$ROOT/App/Resources/build-info.json}"
COUNTER="${STEAD_BUILD_NUMBER_FILE:-$ROOT/dist/build-number}"
GUEST_STAMP="${STEAD_GUEST_STAMP:-$ROOT/App/Resources/guest.img.stamp}"

banner_from_file() {
    local file="$1" version build sha
    [ -f "$file" ] || return 0
    version="$(sed -n 's/.*"version": "\([^"]*\)".*/\1/p' "$file" | head -1)"
    build="$(sed -n 's/.*"build": "\([^"]*\)".*/\1/p' "$file" | head -1)"
    sha="$(sed -n 's/.*"sha": "\([^"]*\)".*/\1/p' "$file" | head -1)"
    [ -n "$version" ] && [ -n "$build" ] || return 0
    printf 'Stead %s (%s) @ %s\n' "$version" "$build" "${sha:-unknown}"
}

if [ "${1:-}" = "--banner" ]; then
    banner_from_file "${2:-$BUILD_INFO_OUT}"
    exit 0
fi

if [ -f "$ROOT/project.yml" ]; then
    version="$(sed -n 's/.*MARKETING_VERSION:[[:space:]]*"\([^"]*\)".*/\1/p' "$ROOT/project.yml" | head -1)"
else
    version=""
fi
[ -n "$version" ] || { printf 'ОШИБКА: нет MARKETING_VERSION в %s/project.yml\n' "$ROOT" >&2; exit 1; }

commits=0
sha="unknown"
branch="unknown"
if git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    commits="$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 0)"
    sha="$(git -C "$ROOT" rev-parse --short=7 HEAD 2>/dev/null || echo unknown)"
    branch="$(git -C "$ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)"
fi

prev=0
if [ -f "$COUNTER" ]; then
    prev="$(tr -dc '0-9' < "$COUNTER" 2>/dev/null || true)"
    prev="${prev:-0}"
fi
if [ "$prev" -ge "$commits" ]; then
    build=$((prev + 1))
else
    build="$commits"
fi
mkdir -p "$(dirname "$COUNTER")"
printf '%s\n' "$build" > "$COUNTER"

date_str="$(date -u +%Y-%m-%d)"

alpine=""
if [ -f "$GUEST_STAMP" ]; then
    alpine="$(sed -n 's/^alpine:[[:space:]]*\([^[:space:]]*\).*/\1/p' "$GUEST_STAMP" | head -1)"
fi

mkdir -p "$(dirname "$BUILD_INFO_OUT")"
cat > "$BUILD_INFO_OUT.tmp.$$" <<JSON
{
  "version": "$version",
  "build": "$build",
  "sha": "$sha",
  "date": "$date_str",
  "branch": "$branch",
  "alpine": "$alpine"
}
JSON
mv "$BUILD_INFO_OUT.tmp.$$" "$BUILD_INFO_OUT"

if [ -f "$INFO_TEMPLATE" ]; then
    mkdir -p "$(dirname "$INFO_OUT")"
    awk -v version="$version" -v build="$build" '{
        gsub(/@STEAD_VERSION@/, version)
        gsub(/@STEAD_BUILD@/, build)
        print
    }' "$INFO_TEMPLATE" > "$INFO_OUT.tmp.$$"
    mv "$INFO_OUT.tmp.$$" "$INFO_OUT"
fi

banner_from_file "$BUILD_INFO_OUT"
