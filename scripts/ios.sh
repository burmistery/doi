#!/usr/bin/env bash
# Сборка iOS-приложения Stead на Linux через xtool.
#
#   ./scripts/ios.sh build    debug .app в App/xtool/
#   ./scripts/ios.sh ipa      подписанный .ipa в dist/
#
# Установка на телефон — ./scripts/install.sh.
# Скрипт устройство не трогает: ни установки, ни запуска.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/App"
XTOOL="$(command -v xtool 2>/dev/null || true)"
[ -n "$XTOOL" ] || XTOOL="$HOME/.local/bin/xtool"
if [ -x "${XTOOL}.lib" ]; then
    XTOOL="${XTOOL}.lib"
fi

if [ -d "$HOME/.local/swift/usr/bin" ]; then
    export PATH="$HOME/.local/swift/usr/bin:$PATH"
fi

die() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }
info() { printf '==> %s\n' "$*"; }

prepare() {
    [ -x "$XTOOL" ] || die "не найден xtool"
    "$ROOT/scripts/fetch-packages.sh"
    "$ROOT/scripts/gen-config.sh"
    "$ROOT/scripts/prepare-guest.sh"
    "$ROOT/scripts/fetch-engine.sh" "$APP"
    "$ROOT/scripts/gen-build-info.sh"
    local icon missing=0
    for icon in AppIcon60x60@2x.png AppIcon60x60@3x.png \
        AppIcon76x76@2x.png AppIcon83.5x83.5@2x.png \
        SteadDark60x60@2x.png SteadDark60x60@3x.png \
        SteadDark76x76@2x.png SteadDark83.5x83.5@2x.png \
        SteadLight60x60@2x.png SteadLight60x60@3x.png \
        SteadLight76x76@2x.png SteadLight83.5x83.5@2x.png \
        SteadNeon60x60@2x.png SteadNeon60x60@3x.png \
        SteadNeon76x76@2x.png SteadNeon83.5x83.5@2x.png \
        SteadFirst60x60@2x.png SteadFirst60x60@3x.png \
        SteadFirst76x76@2x.png SteadFirst83.5x83.5@2x.png; do
        [ -f "$ROOT/App/Resources/$icon" ] || missing=1
    done
    [ "$missing" = 0 ] || "$ROOT/scripts/make-appicon.sh"
    bash "$ROOT/scripts/check-engine.sh" "$APP"
}

cmd_build() {
    prepare
    info "xtool dev build (debug)"
    cd "$APP"
    "$ROOT/scripts/filter-noise.sh" "$XTOOL" dev build -c debug "$@"
    local app
    app="$(ls -d "$APP"/xtool/*.app 2>/dev/null | head -1)"
    info "готово: ${app:-$APP/xtool/}"
}

cmd_ipa() {
    prepare
    mkdir -p "$ROOT/dist"
    info "подписанный .ipa (debug)"
    # Если на диске есть действующий профиль (прошлый .ipa или готовый .app),
    # подписываем локально через rcodesign: это не зависит от внешнего
    # anisette-сервиса xtool. Полная подпись через xtool нужна, когда профиля
    # нет или он истёк, — тогда xtool запрашивает новый профиль у Apple.
    if "$ROOT/scripts/sign-ipa.sh" --check >/dev/null 2>&1; then
        cd "$APP"
        "$ROOT/scripts/filter-noise.sh" "$XTOOL" dev build -c debug "$@"
        "$ROOT/scripts/sign-ipa.sh"
        info "ipa: $ROOT/dist/Stead.ipa"
        return 0
    fi
    info "действующего профиля нет — подпись через xtool (нужен Apple ID)"
    cd "$APP"
    "$ROOT/scripts/filter-noise.sh" "$XTOOL" dev build -c debug -s -i "$@"
    local ipa
    ipa="$(find "$APP" "$ROOT/dist" -maxdepth 3 -name '*.ipa' -newermt '-10 minutes' 2>/dev/null | head -1)"
    if [ -n "$ipa" ]; then
        mkdir -p "$ROOT/dist"
        if [ "$(dirname "$ipa")" != "$ROOT/dist" ]; then
            mv -f "$ipa" "$ROOT/dist/"
            ipa="$ROOT/dist/$(basename "$ipa")"
        fi
        info "ipa: $ipa"
    else
        die "ipa собран, но файл не найден в App/ или dist/"
    fi
}

usage() {
    sed -n '2,/^set -euo/p' "$0" | sed -e 's/^# \{0,1\}//' -e '/^set -euo/d'
}

main() {
    local cmd="${1:-}"
    [ $# -gt 0 ] && shift || true
    case "$cmd" in
        build) cmd_build "$@" ;;
        ipa)   cmd_ipa "$@" ;;
        ''|-h|--help|help) usage ;;
        *) die "неизвестная команда: $cmd (доступны: build, ipa)" ;;
    esac
}

main "$@"
