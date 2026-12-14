#!/usr/bin/env bash
# Проверяет, что в собранный .ipa попал тот же guest.img.zlib, что лежит в
# App/Resources (свежий образ), а не старый из кэша xtool/прошлой сборки.
#
#   scripts/verify-ipa-guest.sh <ipa> <собранный guest.img.zlib>
set -euo pipefail

die() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

IPA="${1:-}"
EXPECTED="${2:-}"
[ -n "$IPA" ] && [ -n "$EXPECTED" ] || die "использование: verify-ipa-guest.sh <ipa> <guest.img.zlib>"
[ -f "$IPA" ] || die "нет .ipa: $IPA"
[ -f "$EXPECTED" ] || die "нет собранного образа гостя: $EXPECTED"
command -v unzip >/dev/null 2>&1 || die "не найден unzip — нечем проверить .ipa: $IPA"

member="$(unzip -Z1 "$IPA" 2>/dev/null | grep -E '(^|/)Payload/[^/]+\.app/guest\.img\.zlib$' | head -1 || true)"
[ -n "$member" ] || die "в .ipa нет guest.img.zlib (ожидался Payload/<имя>.app/guest.img.zlib): $IPA"

want="$(sha256sum "$EXPECTED" | cut -d' ' -f1)"
got="$(unzip -p "$IPA" "$member" | sha256sum | cut -d' ' -f1)"
if [ "$want" != "$got" ]; then
    die "в .ipa другой guest.img.zlib: sha256 $got, собранный $want — в бандл попал старый образ"
fi

printf 'ок: в .ipa свежий guest.img.zlib (sha256 %s)\n' "$want"
