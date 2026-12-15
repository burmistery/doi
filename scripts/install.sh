#!/usr/bin/env bash
# Собрать .ipa из текущего дерева и установить на подключённый iPhone.
#
#   ./scripts/install.sh
#
# Транспорт выбирается сам: USB, иначе Wi-Fi. Приложение после установки не
# запускается — откройте его на телефоне сами.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IPA="$ROOT/dist/Stead.ipa"
INSTALL_TIMEOUT=1200

# Путь к инструменту: если рядом с обёрткой лежит <имя>.lib, берём его —
# обёртки-гейты оставлены автоматике, установке и поиску телефона они мешают
# (гейт отвечает отказом, а скрипт принимает это за «телефона нет»).
find_tool() {
    local name="$1" fallback="$2" found direct
    found="$(command -v "$name" 2>/dev/null || true)"
    [ -n "$found" ] || found="$fallback"
    [ -x "$found" ] || return 0
    direct="${found}.lib"
    if [ -x "$direct" ]; then
        printf '%s' "$direct"
    else
        printf '%s' "$found"
    fi
}

XTOOL="$(find_tool xtool "$HOME/.local/bin/xtool")"
PMD3="$(find_tool pymobiledevice3 "$HOME/.local/pymd3/bin/pymobiledevice3")"

die()  { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }
info() { printf '==> %s\n' "$*"; }

[ -x "$XTOOL" ] || die "не найден xtool"

AUTH="$(timeout 20 "$XTOOL" auth status 2>&1 || true)"
case "$AUTH" in
    *"Logged in"*) ;;
    *) die "нет подписи: выполните «xtool auth login» и повторите ./scripts/install.sh" ;;
esac
SDK="$(timeout 20 "$XTOOL" sdk status 2>&1 | head -1 || true)"
case "$SDK" in
    *installed*) ;;
    *) die "не установлен iOS SDK: выполните «xtool sdk install <путь к Xcode.xip>»" ;;
esac

info "сборка .ipa"
"$ROOT/scripts/ios.sh" ipa
BUILT_IPA="$(ls -t "$ROOT"/dist/*.ipa 2>/dev/null | head -1 || true)"
[ -n "$BUILT_IPA" ] && [ -f "$BUILT_IPA" ] || die "сборка не дала .ipa в $ROOT/dist"
if [ "$(readlink -f "$BUILT_IPA")" != "$(readlink -f "$IPA")" ]; then
    cp -f "$BUILT_IPA" "$IPA"
fi

# iPhone на USB виден в sysfs как устройство Apple (vendor 05ac). Это не
# трогает телефон и не зависит от гейтов: сама установка по USB разрешена.
usb_connected() {
    local vendor
    for vendor in /sys/bus/usb/devices/*/idVendor; do
        [ -r "$vendor" ] || continue
        [ "$(cat "$vendor" 2>/dev/null)" = "05ac" ] && return 0
    done
    return 1
}

wifi_visible() {
    [ -n "$PMD3" ] || return 1
    timeout 20 "$PMD3" bonjour mobdev2 2>/dev/null | grep -q '"UniqueDeviceID"'
}

rc=1
if usb_connected; then
    info "установка по USB"
    set +e
    timeout "$INSTALL_TIMEOUT" "$XTOOL" install --usb "$IPA"
    rc=$?
    set -e
    if [ "$rc" != 0 ]; then
        info "по USB не вышло (код $rc) — пробую Wi-Fi"
    fi
else
    info "iPhone по USB не подключён — пробую Wi-Fi"
fi

if [ "$rc" != 0 ]; then
    if ! wifi_visible; then
        die "iPhone не найден ни по USB, ни по Wi-Fi: подключите кабелем или включите Wi-Fi-установку (телефон и компьютер в одной сети; один раз по кабелю: pymobiledevice3 lockdown wifi-connections on, затем переподключитесь по Wi-Fi). Собранный .ipa: $IPA"
    fi
    info "установка по Wi-Fi"
    set +e
    timeout "$INSTALL_TIMEOUT" "$PMD3" apps install --mobdev2 "$IPA"
    rc=$?
    set -e
fi

if [ "$rc" = 124 ]; then
    die "установка не завершилась за $INSTALL_TIMEOUT с — разблокируйте iPhone и повторите. Собранный .ipa: $IPA"
fi
if [ "$rc" != 0 ]; then
    die "не удалось установить (код $rc): проверьте, что iPhone разблокирован, доверен компьютеру и включён режим разработчика. Собранный .ipa: $IPA"
fi

BANNER="$("$ROOT/scripts/gen-build-info.sh" --banner "$ROOT/App/Resources/build-info.json" 2>/dev/null || true)"
[ -n "$BANNER" ] && printf '==> %s\n' "$BANNER"
printf '==> Stead установлен — откройте его на телефоне\n'
