#!/usr/bin/env bash
# Подхват ресурсов гостя перед сборкой приложения.
#
# Ресурсы из App/xtool.yml (ядро, initramfs, образы дисков, dylib'ы движка,
# rom-файлы) в git не входят: их готовят scripts/prepare-guest.sh и
# scripts/fetch-engine.sh. В чистом worktree (`git worktree add … origin/develop`)
# их нет вовсе, и xtool доходит до упаковки, где падает так:
#
#   Error Code=260 … App/Resources/vmlinuz: No such file or directory
#
# Проверять заранее дешевле: скрипт копирует недостающее из эталонной рабочей
# копии (существующее не перезаписывает) и говорит, что именно взял и откуда,
# а если брать неоткуда — печатает список того, что нужно доготовить.
#
#   scripts/ensure-guest-resources.sh [<каталог App>]
#
# Переменные:
#   STEAD_REFERENCE_ROOT          эталонная копия (по умолчанию ~/Projects/Stead)
#   STEAD_NO_REFERENCE_RESOURCES  =1 — не подхватывать, только проверить
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${1:-$ROOT/App}"
REF="${STEAD_REFERENCE_ROOT:-$HOME/Projects/Stead}"
YML="$APP/xtool.yml"

info() { printf '==> %s\n' "$*"; }

[ -f "$YML" ] || { printf 'ОШИБКА: нет %s — список ресурсов неизвестен\n' "$YML" >&2; exit 1; }

# Список объявленных в xtool.yml ресурсов, которых нет в App (по одному в строке).
missing() {
    awk '/^resources:/{f=1;next} f&&/^[^ -]/{f=0} f&&/^- /{sub(/^- /,"");print}' "$YML" |
        while read -r rel; do
            [ -n "$rel" ] || continue
            [ -e "$APP/$rel" ] || printf '%s\n' "$rel"
        done
}

die_missing() {
    local why="$1"
    printf 'ОШИБКА: нет ресурсов гостя: %s\n' "$(printf '%s' "$2" | paste -sd ',' - | sed 's/,/, /g')" >&2
    printf 'доготовить: ./scripts/prepare-guest.sh (ядро и образы дисков),\n' >&2
    printf '            ./scripts/fetch-engine.sh (dylib'"'"'ы движка и rom-файлы).\n' >&2
    printf '%s\n' "$why" >&2
    exit 1
}

now="$(missing)"
[ -n "$now" ] || exit 0

if [ "${STEAD_NO_REFERENCE_RESOURCES:-0}" = "1" ]; then
    info "подхват из эталона выключен (STEAD_NO_REFERENCE_RESOURCES=1)"
elif [ ! -d "$REF/App" ]; then
    info "эталонной копии нет ($REF/App) — подхватывать неоткуда"
else
    # Копируем по одному файлу: в списке только отсутствующие, поэтому
    # существующее не перезаписывается. --reflink=auto на btrfs даёт COW-копию
    # почти без места и без риска, что правка в сборке дотянется до эталона;
    # где reflink не поддержан, cp молча копирует байты.
    copied=()
    while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        [ -e "$REF/App/$rel" ] || continue
        mkdir -p "$(dirname "$APP/$rel")"
        # --reflink=auto есть только у GNU cp: на macOS копируем байтами.
        cp -a --reflink=auto "$REF/App/$rel" "$APP/$rel" 2>/dev/null ||
            cp -a "$REF/App/$rel" "$APP/$rel"
        copied+=("$rel")
    done <<< "$now"

    if [ "${#copied[@]}" -gt 0 ]; then
        info "подхватил ресурсы гостя из $REF/App — ${#copied[@]} шт.:"
        printf '%s\n' "${copied[@]}" | head -8 | sed 's/^/    + /'
        more=$(( ${#copied[@]} - 8 ))
        [ "$more" -gt 0 ] && printf '    … и ещё %s\n' "$more"
    fi
fi

still="$(missing)"
[ -n "$still" ] || exit 0

if [ "${STEAD_NO_REFERENCE_RESOURCES:-0}" = "1" ]; then
    why="эталон ($REF/App) не используется: подхват выключен STEAD_NO_REFERENCE_RESOURCES=1"
else
    why="в эталоне ($REF/App) их тоже нет — подхватывать неоткуда"
fi
die_missing "$why" "$still"
