#!/usr/bin/env bash
# Сборка iOS-приложения Stead на Linux через xtool.
#
#   ./scripts/ios.sh build    debug .app в App/xtool/
#   ./scripts/ios.sh ipa      .ipa в dist/ (для передачи, не для App Store)
#
# Установка на телефон — одной командой: ./scripts/install.sh
# Этот скрипт устройство не трогает: ни установки, ни запуска, ни снимков.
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

require_tool() {
    [ -x "$XTOOL" ] || die "xtool не найден. Установите его по шагам из docs/ios-device.md."
}

# Ресурсы гостя (ядро, initramfs, образы дисков, dylib'ы движка, rom-файлы)
# в git не входят. Единый кэш — ~/.cache/stead (scripts/cache-env.sh):
# ensure-guest-resources.sh кладёт их в App из кэша, а если кэш пуст или
# устарел — сам готовит prepare-guest.sh и fetch-engine.sh.
ensure_guest_resources() {
    local helper="$ROOT/scripts/ensure-guest-resources.sh"
    [ -x "$helper" ] || die "нет скрипта подхвата ресурсов гостя: $helper"
    "$helper" "$APP"
}

cmd_build() {
    require_tool
    # Версия, номер сборки, sha, дата и Info.plist — до компиляции.
    "$ROOT/scripts/gen-build-info.sh"
    ensure_guest_resources
    # Движок — до сборки, а не «на телефоне»: без QEMU сборка не выпускается.
    bash "$ROOT/scripts/check-engine.sh" "$APP"
    info "xtool dev build (debug)"
    cd "$APP"
    "$ROOT/scripts/filter-noise.sh" "$XTOOL" dev build -c debug "$@"
    local app
    app="$(ls -d "$APP"/xtool/*.app 2>/dev/null | head -1)"
    info "готово: ${app:-$APP/xtool/}"
}

cmd_ipa() {
    require_tool
    "$ROOT/scripts/gen-build-info.sh"
    ensure_guest_resources
    bash "$ROOT/scripts/check-engine.sh" "$APP"
    mkdir -p "$ROOT/dist"
    info "подписанный .ipa (debug)"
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
    # Сборка в основном дереве владельца пишет App/xtool, dist и .build в его
    # рабочую копию: боту — отказ, владельцу — предупреждение (docs/dev.md).
    case "$cmd" in
        build|ipa) "$ROOT/scripts/guard-main-build.sh" || exit $? ;;
    esac
    case "$cmd" in
        build) cmd_build "$@" ;;
        ipa)   cmd_ipa "$@" ;;
        ''|-h|--help|help) usage ;;
        *) die "неизвестная команда: $cmd (доступны: build, ipa)" ;;
    esac
}

main "$@"
