#!/usr/bin/env bash
# Кладёт в проект движок: dylib'ы QEMU для iOS (TCI) и rom-файлы.
#
# Источник — sysroot, который UTM собирает в своём CI (`Sysroot-ios-tci-arm64`).
# Собирать QEMU самим не нужно: там уже готовый aarch64-softmmu с TCG-интерпретатором,
# то есть без JIT — единственный вариант, разрешённый на iOS.
#
# Готовый движок живёт в кэше вне репозитория: ~/.cache/stead/engine
# (scripts/cache-env.sh): frameworks/*.dylib с пропатченными путями @loader_path
# и bios/*. Из кэша он копируется в App/Frameworks и App/Resources/bios.
# Чистка рабочего дерева кэш не задевает.
#
# Откуда брать, если кэша нет:
#   1. локальный sysroot в ${WORK:-~/sysroot-work} (sysroot-iOS-TCI-arm64/ или
#      sysroot.tgz) — работает без сети;
#   2. иначе — артефакт Sysroot-ios-tci-arm64 из GitHub Actions репозитория
#      utmapp/UTM; артефакты приватные, нужен авторизованный gh (gh auth login).
#
#   ./scripts/fetch-engine.sh            # из кэша, иначе из sysroot/gh
#   ARTIFACT_ID=16119253851 ./scripts/fetch-engine.sh
#   FORCE=1 ./scripts/fetch-engine.sh    # перезаполнить кэш из sysroot
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
"$ROOT/scripts/guard-main-build.sh"
# shellcheck source=scripts/cache-env.sh
source "$ROOT/scripts/cache-env.sh"

APP="${1:-$ROOT/App}"
YML="$APP/xtool.yml"
WORK="${WORK:-$HOME/sysroot-work}"
ARTIFACT_ID="${ARTIFACT_ID:-}"
CACHE_FW="$STEAD_CACHE_ENGINE/frameworks"
CACHE_BIOS="$STEAD_CACHE_ENGINE/bios"

info() { printf '==> %s\n' "$*"; }
die()  { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

[ -f "$YML" ] || die "нет $YML — список ресурсов движка неизвестен"

# Манифест движка — сам xtool.yml: dylib'ы Frameworks/ и rom-файлы Resources/bios/.
engine_rel() {
    awk '/^resources:/{f=1;next} f&&/^[[:space:]]*(#|$)/{next} f&&/^[^ -]/{f=0} f&&/^- /{sub(/^- /,"");print}' "$YML" |
        awk '/^Frameworks\/.*\.dylib$/ || /^Resources\/bios\//'
}

cache_path_of() {
    case "$1" in
        Frameworks/*)     printf '%s\n' "$CACHE_FW/$(basename "$1")" ;;
        Resources/bios/*) printf '%s\n' "$CACHE_BIOS/$(basename "$1")" ;;
        *)                printf '%s\n' "$STEAD_CACHE_ENGINE/$(basename "$1")" ;;
    esac
}

cache_missing() {
    local rel p
    while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        p="$(cache_path_of "$rel")"
        [ -s "$p" ] || printf '%s\n' "$rel"
    done < <(engine_rel)
}

# Атомарная запись в кэш: недописанный dylib не должен выглядеть готовым.
cache_put() {
    local src="$1" dest="$2"
    mkdir -p "$(dirname "$dest")"
    stead_cp "$src" "$dest.tmp.$$"
    mv -f "$dest.tmp.$$" "$dest"
}

ensure_sysroot() {
    mkdir -p "$WORK"
    local dir="$WORK/sysroot-iOS-TCI-arm64"
    if [ -d "$dir/lib" ] && [ -d "$dir/share/qemu" ]; then
        return 0
    fi
    if [ ! -f "$WORK/sysroot.tgz" ]; then
        info "ищу свежий Sysroot-ios-tci-arm64 (нужен авторизованный gh)"
        if [ -z "$ARTIFACT_ID" ]; then
            ARTIFACT_ID="$(gh api "repos/utmapp/UTM/actions/artifacts?per_page=100" \
                --jq '[.artifacts[] | select(.name=="Sysroot-ios-tci-arm64" and .expired==false)][0].id')" \
                || die "не удалось запросить артефакты utmapp/UTM — нужен «gh auth login» (docs/dev.md)"
        fi
        [ -n "$ARTIFACT_ID" ] && [ "$ARTIFACT_ID" != "null" ] \
            || die "артефакт Sysroot-ios-tci-arm64 не найден в utmapp/UTM (docs/dev.md)"
        info "артефакт $ARTIFACT_ID"
        rm -f "$WORK/sysroot.zip"
        gh api "repos/utmapp/UTM/actions/artifacts/$ARTIFACT_ID/zip" > "$WORK/sysroot.zip" \
            || die "не удалось скачать артефакт $ARTIFACT_ID (docs/dev.md)"
        (cd "$WORK" && unzip -oq sysroot.zip)
    fi
    info "распаковываю $WORK/sysroot.tgz"
    tar xzf "$WORK/sysroot.tgz" -C "$WORK" --wildcards \
        'sysroot-iOS-TCI-arm64/lib/*.dylib' \
        'sysroot-iOS-TCI-arm64/include/*' \
        'sysroot-iOS-TCI-arm64/share/qemu/*' 2>/dev/null || true
    [ -d "$dir/lib" ] && [ -d "$dir/share/qemu" ] \
        || die "в $WORK/sysroot.tgz нет sysroot-iOS-TCI-arm64/{lib,share/qemu}"
}

fill_cache() {
    ensure_sysroot
    local dir="$WORK/sysroot-iOS-TCI-arm64" rel src
    mkdir -p "$CACHE_FW" "$CACHE_BIOS"
    info "кладу движок в кэш $STEAD_CACHE_ENGINE"
    while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        case "$rel" in
            Frameworks/*)     src="$dir/lib/$(basename "$rel")" ;;
            Resources/bios/*) src="$dir/share/qemu/$(basename "$rel")" ;;
        esac
        if [ ! -f "$src" ]; then
            printf 'ВНИМАНИЕ: в sysroot нет %s\n' "$(basename "$rel")" >&2
            continue
        fi
        cache_put "$src" "$(cache_path_of "$rel")"
    done < <(engine_rel)

    # Пути внутри dylib'ов — на @loader_path (иначе на телефоне их нет).
    info "правлю пути внутри dylib на @loader_path"
    python3 "$ROOT/scripts/patch-dylibs.py" "$CACHE_FW" | tail -1
}

install_to_app() {
    local rel src dest
    while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        src="$(cache_path_of "$rel")"
        dest="$APP/$rel"
        [ -f "$src" ] || continue
        mkdir -p "$(dirname "$dest")"
        # Через временный файл и mv: разрывает возможную жёсткую ссылку и не
        # оставляет недописанный dylib в бандле.
        stead_cp "$src" "$dest.tmp.$$"
        mv -f "$dest.tmp.$$" "$dest"
    done < <(engine_rel)
}

if [ "${FORCE:-0}" = "1" ] || [ -n "$(cache_missing)" ]; then
    fill_cache
fi

missing="$(cache_missing)"
if [ -n "$missing" ]; then
    die "в кэше движка ($STEAD_CACHE_ENGINE) не хватает: $(printf '%s' "$missing" | paste -sd ',' - | sed 's/,/, /g').
         проверьте sysroot в $WORK (или ARTIFACT_ID) и повторите ./scripts/fetch-engine.sh (docs/dev.md)."
fi

info "движок в кэше: $STEAD_CACHE_ENGINE"
install_to_app

# Всё, что перечислено в xtool.yml, обязано оказаться в App.
still=""
while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    [ -e "$APP/$rel" ] || still="$still${still:+, }$rel"
done < <(engine_rel)
[ -z "$still" ] || die "после копирования из кэша в App нет: $still"

info "готово"
du -sh "$APP/Frameworks" "$APP/Resources/bios"
