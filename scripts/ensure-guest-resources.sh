#!/usr/bin/env bash
# Подхват/подготовка ресурсов гостя перед сборкой приложения.
#
# Ресурсы из App/xtool.yml (ядро, initramfs, образы дисков, dylib'ы движка,
# rom-файлы) в git не входят. В чистом worktree (`git worktree add … origin/develop`)
# их нет вовсе, и xtool доходит до упаковки, где падает так:
#
#   Error Code=260 … App/Resources/vmlinuz: No such file or directory
#
# Готовые ресурсы лежат в едином кэше вне репозитория: ~/.cache/stead
# (scripts/cache-env.sh) — в рабочем дереве владельца «эталона» больше нет,
# чистка его не ломает сборку. Этот скрипт сам зовёт scripts/prepare-guest.sh
# и scripts/fetch-engine.sh, если в App чего-то нет; те берут из кэша, а если
# кэш пуст или устарел — собирают (образ гостя из guest/, движок из sysroot).
# Сборка из чистого клона работает одной командой.
#
# Образ гостя проверяется по отметке сборки (`guest.img.stamp`, её пишет
# `scripts/prepare-guest.sh` по хешам `guest/init/*`). Если отметки нет или она
# не совпадает с исходниками — образ пересобирается из `guest/`, а не берётся
# готовым: иначе фикс `guest/init/dev` в git есть, а в бандле старый rootfs, и
# гость пишет «Service 'hwdrivers' needs non existent service 'dev'» (запуск
# #118/#126, 14.12).
#
#   scripts/ensure-guest-resources.sh [<каталог App>]
#
# Переменные:
#   STEAD_CACHE          каталог кэша (по умолчанию ~/.cache/stead, cache-env.sh)
#   STEAD_NO_PREPARE     =1 — не готовить автоматически, только проверить
#   STEAD_PREPARE_GUEST  чем готовить/пересобирать образ (по умолчанию
#                        scripts/prepare-guest.sh; тесты подставляют свой)
#   STEAD_FETCH_ENGINE   чем готовить движок (по умолчанию scripts/fetch-engine.sh)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
"$ROOT/scripts/guard-main-build.sh"
# shellcheck source=scripts/cache-env.sh
source "$ROOT/scripts/cache-env.sh"
APP="${1:-$ROOT/App}"
YML="$APP/xtool.yml"

info() { printf '==> %s\n' "$*"; }

[ -f "$YML" ] || { printf 'ОШИБКА: нет %s — список ресурсов неизвестен\n' "$YML" >&2; exit 1; }

# Список объявленных в xtool.yml ресурсов, которых нет в App (по одному в строке).
missing() {
    awk '/^resources:/{f=1;next} f&&/^[[:space:]]*(#|$)/{next} f&&/^[^ -]/{f=0} f&&/^- /{sub(/^- /,"");print}' "$YML" |
        while read -r rel; do
            [ -n "$rel" ] || continue
            # Сведения о сборке генерирует gen-build-info.sh перед сборкой —
            # это не ресурсы гостя.
            case "$rel" in
                Resources/build-info.json) continue ;;
            esac
            [ -e "$APP/$rel" ] || printf '%s\n' "$rel"
        done
}

die_missing() {
    local why="$1"
    printf 'ОШИБКА: нет ресурсов гостя: %s\n' "$(printf '%s' "$2" | paste -sd ',' - | sed 's/,/, /g')" >&2
    printf 'подготовить: ./scripts/prepare-guest.sh (ядро и образы дисков),\n' >&2
    printf "             ./scripts/fetch-engine.sh (dylib'ы движка и rom-файлы).\n" >&2
    printf 'кэш: %s (удаление — только ./scripts/clear-cache.sh)\n' "$STEAD_CACHE" >&2
    printf '%s\n' "$why" >&2
    exit 1
}

run_prepare_guest() {
    local prepare="${STEAD_PREPARE_GUEST:-$ROOT/scripts/prepare-guest.sh}"
    if ! GUEST_OUT_DIR="$APP/Resources" "$prepare"; then
        printf 'ОШИБКА: образ гостя не подготовлен (prepare-guest.sh вернул ошибку) — сборка остановлена\n' >&2
        exit 1
    fi
}

run_fetch_engine() {
    local fetch="${STEAD_FETCH_ENGINE:-$ROOT/scripts/fetch-engine.sh}"
    if ! "$fetch" "$APP"; then
        printf 'ОШИБКА: движок не подготовлен (fetch-engine.sh вернул ошибку) — сборка остановлена\n' >&2
        exit 1
    fi
}

# Заполняет GUEST_IMAGE_PROBLEM: пусто — образа нет или он собран из текущих
# guest/init; иначе — почему образ нельзя класть в бандл.
GUEST_IMAGE_PROBLEM=""
guest_image_state() {
    GUEST_IMAGE_PROBLEM=""
    local image="$APP/Resources/guest.img.zlib"
    local stamp="$APP/Resources/guest.img.stamp"
    [ -f "$image" ] || return 0
    if [ ! -f "$stamp" ]; then
        GUEST_IMAGE_PROBLEM="нет отметки сборки"
        return 0
    fi
    local stale=() seen=" "
    local path name hash now
    for path in "$ROOT"/guest/init/*; do
        [ -f "$path" ] || continue
        name="$(basename "$path")"
        now="$(sha256sum "$path" | cut -d' ' -f1)"
        hash="$(awk -v n="$name" '$2 == n {print $1}' "$stamp" | head -1)"
        if [ -z "$hash" ]; then
            stale+=("$name: нет в отметке")
        elif [ "$hash" != "$now" ]; then
            stale+=("$name")
        elif [ "$path" -nt "$image" ]; then
            # Тот же хеш, но файл трогали после сборки образа (например,
            # поправили и вернули, либо образ подменили старым файлом):
            # пересобираем, чтобы не полагаться на время файловой системы.
            stale+=("$name: новее образа")
        fi
        seen="$seen$name "
    done
    while read -r hash name; do
        [ -n "$name" ] || continue
        # Строки-метаданные («собрано: …», «alpine: …») — не init-скрипты.
        case "$hash" in *[!0-9a-f]*) continue ;; esac
        case "$seen" in
            *" $name "*) ;;
            *) stale+=("$name: нет в guest/init") ;;
        esac
    done <"$stamp"
    if [ "${#stale[@]}" -gt 0 ]; then
        GUEST_IMAGE_PROBLEM="собран из других init-скриптов: $(printf '%s' "${stale[*]}" | paste -sd, - | sed 's/,/, /g')"
    fi
}

ensure_guest_image() {
    guest_image_state
    [ -z "$GUEST_IMAGE_PROBLEM" ] && return 0
    info "образ гостя не из этого дерева ($GUEST_IMAGE_PROBLEM) — пересобираю из guest/"
    run_prepare_guest
    guest_image_state
    if [ -n "$GUEST_IMAGE_PROBLEM" ]; then
        printf 'ОШИБКА: после пересборки образ всё ещё не из этого дерева: %s\n' "$GUEST_IMAGE_PROBLEM" >&2
        exit 1
    fi
}

now="$(missing)"
if [ -n "$now" ] && [ "${STEAD_NO_PREPARE:-0}" != "1" ]; then
    guest_now="$(printf '%s\n' "$now" | awk '/^Resources\/(vmlinuz|initramfs-virt|guest\.img\.zlib|data\.img\.zlib|data\.img\.map\.json)$/')"
    engine_now="$(printf '%s\n' "$now" | grep -vE '^Resources/(vmlinuz|initramfs-virt|guest\.img\.zlib|data\.img\.zlib|data\.img\.map\.json)$' || true)"
    if [ -n "$guest_now" ]; then
        info "нет гостевых ресурсов: $(printf '%s' "$guest_now" | paste -sd ',' - | sed 's/,/, /g') — готовлю (кэш $STEAD_CACHE)"
        run_prepare_guest
    fi
    if [ -n "$engine_now" ]; then
        info "нет движка: $(printf '%s' "$engine_now" | paste -sd ',' - | sed 's/,/, /g') — готовлю (кэш $STEAD_CACHE)"
        run_fetch_engine
    fi
fi

still="$(missing)"
if [ -n "$still" ]; then
    if [ "${STEAD_NO_PREPARE:-0}" = "1" ]; then
        why="авто-подготовка выключена (STEAD_NO_PREPARE=1)"
    else
        why="после подготовки их всё ещё нет — смотрите ошибки выше"
    fi
    die_missing "$why" "$still"
fi

ensure_guest_image
exit 0
