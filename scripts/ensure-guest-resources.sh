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
#   STEAD_REFERENCE_ROOT          эталонная копия (по умолчанию ~/Projects/Stead)
#   STEAD_NO_REFERENCE_RESOURCES  =1 — не подхватывать, только проверить
#   STEAD_PREPARE_GUEST           чем пересобирать образ (по умолчанию
#                                 scripts/prepare-guest.sh; тесты подставляют свой)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
"$ROOT/scripts/guard-main-build.sh"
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
    printf 'доготовить: ./scripts/prepare-guest.sh (ядро и образы дисков),\n' >&2
    printf '            ./scripts/fetch-engine.sh (dylib'"'"'ы движка и rom-файлы).\n' >&2
    printf '%s\n' "$why" >&2
    exit 1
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
    local prepare="${STEAD_PREPARE_GUEST:-$ROOT/scripts/prepare-guest.sh}"
    if [ "$prepare" = "$ROOT/scripts/prepare-guest.sh" ]; then
        # База rootfs/ядро/initramfs в git не входит: если своего dist/guest нет,
        # берём её из эталонной копии (только эти три файла, не образ).
        local absent=0 f
        for f in rootfs.tar.zst vmlinuz initramfs-virt; do
            [ -f "$ROOT/dist/guest/$f" ] || absent=1
        done
        if [ "$absent" = 1 ] && [ -f "$REF/dist/guest/rootfs.tar.zst" ] \
           && [ -f "$REF/dist/guest/vmlinuz" ] && [ -f "$REF/dist/guest/initramfs-virt" ]; then
            mkdir -p "$ROOT/dist/guest"
            for f in rootfs.tar.zst vmlinuz initramfs-virt; do
                [ -e "$ROOT/dist/guest/$f" ] && continue
                cp -al "$REF/dist/guest/$f" "$ROOT/dist/guest/$f" 2>/dev/null ||
                    cp -a "$REF/dist/guest/$f" "$ROOT/dist/guest/$f"
            done
            info "база гостя взята из $REF/dist/guest (rootfs, ядро, initramfs)"
        fi
    fi
    if ! "$prepare"; then
        printf 'ОШИБКА: образ гостя не пересобран из guest/ — сборка остановлена\n' >&2
        exit 1
    fi
    guest_image_state
    if [ -n "$GUEST_IMAGE_PROBLEM" ]; then
        printf 'ОШИБКА: после пересборки образ всё ещё не из этого дерева: %s\n' "$GUEST_IMAGE_PROBLEM" >&2
        exit 1
    fi
}

now="$(missing)"
if [ -n "$now" ]; then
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

        # Отметка образа едет вместе с образом: по ней следующий шаг поймёт,
        # совпадает ли образ с guest/init этого дерева, не пересобирая лишний раз.
        if [ -f "$APP/Resources/guest.img.zlib" ] && [ ! -f "$APP/Resources/guest.img.stamp" ] \
           && [ -f "$REF/App/Resources/guest.img.stamp" ]; then
            cp -a --reflink=auto "$REF/App/Resources/guest.img.stamp" "$APP/Resources/guest.img.stamp" 2>/dev/null ||
                cp -a "$REF/App/Resources/guest.img.stamp" "$APP/Resources/guest.img.stamp"
        fi

        if [ "${#copied[@]}" -gt 0 ]; then
            info "подхватил ресурсы гостя из $REF/App — ${#copied[@]} шт.:"
            printf '%s\n' "${copied[@]}" | head -8 | sed 's/^/    + /'
            more=$(( ${#copied[@]} - 8 ))
            [ "$more" -gt 0 ] && printf '    … и ещё %s\n' "$more"
        fi
    fi
fi

still="$(missing)"
if [ -n "$still" ]; then
    if [ "${STEAD_NO_REFERENCE_RESOURCES:-0}" = "1" ]; then
        why="эталон ($REF/App) не используется: подхват выключен STEAD_NO_REFERENCE_RESOURCES=1"
    else
        why="в эталоне ($REF/App) их тоже нет — подхватывать неоткуда"
    fi
    die_missing "$why" "$still"
fi

ensure_guest_image
exit 0
