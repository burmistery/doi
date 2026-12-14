#!/usr/bin/env bash
# Явное удаление кэша гостевых ресурсов и движка (~/.cache/stead).
#
# Обычная сборка, чистка worktree и guard-main кэш не удаляют: без него
# пришлось бы заново собирать образ гостя и качать sysroot QEMU.
#
#   ./scripts/clear-cache.sh
#   STEAD_CACHE=/tmp/stead-cache ./scripts/clear-cache.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/cache-env.sh
source "$ROOT/scripts/cache-env.sh"

[ -n "${STEAD_CACHE:-}" ] && [ "$STEAD_CACHE" != "/" ] && [ "$STEAD_CACHE" != "$HOME" ] \
    || { printf 'ОШИБКА: подозрительный путь кэша: %q\n' "${STEAD_CACHE:-}" >&2; exit 1; }

if [ ! -e "$STEAD_CACHE" ]; then
    printf '==> кэш уже пуст: %s\n' "$STEAD_CACHE"
    exit 0
fi

printf '==> удаляю кэш: %s (%s)\n' "$STEAD_CACHE" "$(du -sh "$STEAD_CACHE" 2>/dev/null | cut -f1 || echo '?')"
rm -rf -- "$STEAD_CACHE"
printf '==> готово, следующая сборка подготовит ресурсы заново\n'
