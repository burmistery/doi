#!/usr/bin/env bash
# Тест проверки бандла: в .ipa должен лежать ровно собранный guest.img.zlib.
#   ./scripts/test-ipa-guest.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CHECK="$ROOT/scripts/verify-ipa-guest.sh"
[ -x "$CHECK" ] || { printf 'нет %s\n' "$CHECK" >&2; exit 1; }
command -v zip >/dev/null 2>&1 || { printf 'нет утилиты zip\n' >&2; exit 1; }
command -v unzip >/dev/null 2>&1 || { printf 'нет утилиты unzip\n' >&2; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fails=0
ok()  { printf 'ok   — %s\n' "$*"; }
bad() { printf 'FAIL — %s\n' "$*" >&2; fails=$((fails+1)); }

run() { set +e; OUT="$("$CHECK" "$1" "$2" 2>&1)"; CODE=$?; set -e; }

# Собираем .ipa из каталога Payload/Stead.app с заданным содержимым образа.
make_ipa() { # $1 — каталог, $2 — путь к .ipa, $3 — содержимое guest.img.zlib, $4 — absent
    local dir="$1" ipa="$2" content="$3" absent="${4:-}"
    mkdir -p "$dir/Payload/Stead.app"
    printf 'other\n' > "$dir/Payload/Stead.app/vmlinuz"
    if [ "$absent" != absent ]; then
        printf '%s\n' "$content" > "$dir/Payload/Stead.app/guest.img.zlib"
    fi
    rm -f "$ipa"
    ( cd "$dir" && zip -qry "$ipa" Payload )
}

printf 'fresh-image\n' > "$TMP/built.zlib"

make_ipa "$TMP/match" "$TMP/match.ipa" "fresh-image"
run "$TMP/match.ipa" "$TMP/built.zlib"
if [ "$CODE" -eq 0 ] && grep -q 'свежий guest.img.zlib' <<< "$OUT"; then
    ok "в .ipa тот же guest.img.zlib — проверка прошла"
else
    bad "совпадающий образ: код $CODE, вывод: $OUT"
fi

make_ipa "$TMP/stale" "$TMP/stale.ipa" "old-image-without-dev"
run "$TMP/stale.ipa" "$TMP/built.zlib"
if [ "$CODE" -ne 0 ] && grep -q 'старый образ' <<< "$OUT"; then
    ok "в .ipa старый guest.img.zlib — сборка падает"
else
    bad "старый образ: код $CODE, вывод: $OUT"
fi

make_ipa "$TMP/absent" "$TMP/absent.ipa" "" absent
run "$TMP/absent.ipa" "$TMP/built.zlib"
if [ "$CODE" -ne 0 ] && grep -q 'нет guest.img.zlib' <<< "$OUT"; then
    ok "в .ipa нет guest.img.zlib — сборка падает"
else
    bad "образ отсутствует: код $CODE, вывод: $OUT"
fi

if [ "$fails" -ne 0 ]; then
    printf '\n%d проверок не прошло\n' "$fails" >&2
    exit 1
fi
printf '\nвсе проверки прошли\n'
