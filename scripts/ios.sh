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

# Каталоги локализации ru.lproj/en.lproj: xtool.yml resources копирует файлы
# плоско в корень .app, поэтому .lproj раскладываются после xtool dev build и
# до подписи/упаковки в .ipa. Каталог App/Localization готовит frontend;
# если его ещё нет, сборка не падает — просто без локализации.
copy_localizations() {
    local app="$1"
    local loc="${STEAD_LOCALIZATION_DIR:-$APP/Localization}"
    [ -d "$app" ] || die "не найден собранный .app: $app"
    # Убираем прежние каталоги, чтобы в бандле не осталась старая локализация.
    rm -rf "$app/ru.lproj" "$app/en.lproj"
    if [ ! -d "$loc" ]; then
        info "App/Localization нет — ru.lproj/en.lproj не добавляю"
        return 0
    fi
    local copied=0 lang dir file
    for lang in ru en; do
        dir="$loc/$lang.lproj"
        [ -d "$dir" ] || {
            info "нет $dir — пропускаю"
            continue
        }
        for file in Localizable.strings InfoPlist.strings; do
            [ -f "$dir/$file" ] || die "в $dir нет $file"
        done
        rm -rf "$app/$lang.lproj"
        cp -R "$dir" "$app/$lang.lproj"
        copied=$((copied + 1))
    done
    if [ "$copied" -eq 0 ]; then
        info "в App/Localization нет ru.lproj/en.lproj — пропускаю"
    else
        info "локализация: каталоги .lproj добавлены в $(basename "$app")"
    fi
}

prepare() {
    [ -x "$XTOOL" ] || die "не найден xtool"
    "$ROOT/scripts/fetch-packages.sh"
    "$ROOT/scripts/gen-config.sh"
    "$ROOT/scripts/prepare-guest.sh"
    "$ROOT/scripts/fetch-engine.sh" "$APP"
    "$ROOT/scripts/gen-build-info.sh"
    # Иконки перегенерируются перед каждой сборкой: App/Resources в .gitignore,
    # иначе в рабочей копии остаются старые PNG от прошлых версий.
    "$ROOT/scripts/make-appicon.sh" >/dev/null
    bash "$ROOT/scripts/check-engine.sh" "$APP"
}

cmd_build() {
    prepare
    info "xtool dev build (debug)"
    cd "$APP"
    "$ROOT/scripts/filter-noise.sh" "$XTOOL" dev build -c debug "$@"
    local app
    app="$(ls -d "$APP"/xtool/*.app 2>/dev/null | head -1)"
    [ -n "$app" ] || die "после сборки не найден .app в $APP/xtool"
    copy_localizations "$app"
    info "готово: $app"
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
        local app
        app="$(ls -d "$APP"/xtool/*.app 2>/dev/null | head -1)"
        [ -n "$app" ] || die "после сборки не найден .app в $APP/xtool"
        copy_localizations "$app"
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
        # xtool подписал .app и упаковал .ipa до копирования .lproj: кладём
        # каталоги в .app и переподписываем с профилем из только что созданного
        # .ipa (sign-ipa.sh возьмёт embedded.mobileprovision оттуда).
        local app
        app="$(ls -d "$APP"/xtool/*.app 2>/dev/null | head -1)"
        if [ -n "$app" ]; then
            copy_localizations "$app"
            "$ROOT/scripts/sign-ipa.sh"
            ipa="$ROOT/dist/Stead.ipa"
            info "ipa: $ipa"
        else
            info "ПРЕДУПРЕЖДЕНИЕ: .app не найден после подписи xtool — .lproj в .ipa не попали"
            info "ipa: $ipa"
        fi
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
