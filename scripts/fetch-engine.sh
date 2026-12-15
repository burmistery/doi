#!/usr/bin/env bash
# Кладёт движок в бандл: dylib'ы QEMU для iOS (TCI, aarch64-softmmu) и
# rom-файлы. Список — Frameworks/*.dylib и Resources/bios/* из App/xtool.yml.
#
# Готовый движок хранится в кэше сборки (${STEAD_CACHE:-~/.cache/stead}/engine)
# и копируется в App/Frameworks и App/Resources/bios. Если кэша нет, берётся
# из локального sysroot (${WORK:-~/sysroot-work}) или артефакта
# Sysroot-ios-tci-arm64 репозитория utmapp/UTM (нужен `gh auth login`).
#
#   ./scripts/fetch-engine.sh
#   ARTIFACT_ID=<id> ./scripts/fetch-engine.sh
#   FORCE=1 ./scripts/fetch-engine.sh   перезаполнить кэш из sysroot
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${1:-$ROOT/App}"
YML="$APP/xtool.yml"
CACHE="${STEAD_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/stead}/engine"
CACHE_FW="$CACHE/frameworks"
CACHE_BIOS="$CACHE/bios"
WORK="${WORK:-$HOME/sysroot-work}"
ARTIFACT_ID="${ARTIFACT_ID:-}"

info() { printf '==> %s\n' "$*"; }
die()  { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

[ -f "$YML" ] || die "нет $YML — список ресурсов движка неизвестен"

stead_cp() { cp -a --reflink=auto "$@" 2>/dev/null || cp -a "$@"; }

engine_rel() {
    awk '/^resources:/{f=1;next} f&&/^[[:space:]]*(#|$)/{next} f&&/^[^ -]/{f=0} f&&/^- /{sub(/^- /,"");print}' "$YML" |
        awk '/^Frameworks\/.*\.dylib$/ || /^Resources\/bios\//'
}

cache_path_of() {
    case "$1" in
        Frameworks/*)     printf '%s\n' "$CACHE_FW/$(basename "$1")" ;;
        Resources/bios/*) printf '%s\n' "$CACHE_BIOS/$(basename "$1")" ;;
        *)                printf '%s\n' "$CACHE/$(basename "$1")" ;;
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
        info "скачиваю sysroot (артефакт utmapp/UTM)"
        if [ -z "$ARTIFACT_ID" ]; then
            ARTIFACT_ID="$(gh api "repos/utmapp/UTM/actions/artifacts?per_page=100" \
                --jq '[.artifacts[] | select(.name=="Sysroot-ios-tci-arm64" and .expired==false)][0].id')" \
                || die "не удалось запросить артефакты utmapp/UTM — выполните «gh auth login»"
        fi
        [ -n "$ARTIFACT_ID" ] && [ "$ARTIFACT_ID" != "null" ] \
            || die "артефакт Sysroot-ios-tci-arm64 не найден в utmapp/UTM"
        rm -f "$WORK/sysroot.zip"
        gh api "repos/utmapp/UTM/actions/artifacts/$ARTIFACT_ID/zip" > "$WORK/sysroot.zip" \
            || die "не удалось скачать артефакт $ARTIFACT_ID"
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
    while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        case "$rel" in
            Frameworks/*)     src="$dir/lib/$(basename "$rel")" ;;
            Resources/bios/*) src="$dir/share/qemu/$(basename "$rel")" ;;
        esac
        [ -f "$src" ] || die "в sysroot нет $(basename "$rel")"
        cache_put "$src" "$(cache_path_of "$rel")"
    done < <(engine_rel)

    python3 "$ROOT/scripts/patch-dylibs.py" "$CACHE_FW" >/dev/null
}

install_to_app() {
    local rel src dest
    while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        src="$(cache_path_of "$rel")"
        dest="$APP/$rel"
        [ -f "$src" ] || continue
        mkdir -p "$(dirname "$dest")"
        stead_cp "$src" "$dest.tmp.$$"
        mv -f "$dest.tmp.$$" "$dest"
    done < <(engine_rel)
}

if [ "${FORCE:-0}" = "1" ] || [ -n "$(cache_missing)" ]; then
    fill_cache
fi

missing="$(cache_missing)"
if [ -n "$missing" ]; then
    die "не хватает файлов движка: $(printf '%s' "$missing" | paste -sd ',' - | sed 's/,/, /g')
         проверьте sysroot в $WORK или ARTIFACT_ID и повторите ./scripts/fetch-engine.sh"
fi

install_to_app

still=""
while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    [ -e "$APP/$rel" ] || still="$still${still:+, }$rel"
done < <(engine_rel)
[ -z "$still" ] || die "в App нет: $still"

info "движок готов"
