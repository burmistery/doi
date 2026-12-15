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

XTOOL="$(command -v xtool 2>/dev/null || true)"
[ -n "$XTOOL" ] || XTOOL="$HOME/.local/bin/xtool"
PMD3="$(command -v pymobiledevice3 2>/dev/null || true)"
[ -n "$PMD3" ] || PMD3="$HOME/.local/pymd3/bin/pymobiledevice3"

die()  { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }
info() { printf '==> %s\n' "$*"; }

[ -x "$XTOOL" ] || die "не найден xtool"
[ -x "$PMD3" ] || PMD3=""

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

usb_visible() {
    local out
    out="$(timeout 10 "$XTOOL" devices --usb --no-wait 2>/dev/null || true)"
    [ -n "$out" ]
}

wifi_visible() {
    [ -n "$PMD3" ] || return 1
    timeout 15 "$PMD3" bonjour mobdev2 2>/dev/null | grep -q '"UniqueDeviceID"'
}

if usb_visible; then
    TRANSPORT=usb
elif wifi_visible; then
    TRANSPORT=wifi
else
    die "iPhone не найден: подключите кабелем или включите Wi-Fi-установку. Собранный .ipa: $IPA"
fi

info "установка ($TRANSPORT)"
set +e
if [ "$TRANSPORT" = usb ]; then
    timeout "$INSTALL_TIMEOUT" "$XTOOL" install --usb "$IPA"
    rc=$?
else
    timeout "$INSTALL_TIMEOUT" "$PMD3" apps install --mobdev2 "$IPA"
    rc=$?
fi
set -e

if [ "$rc" = 124 ]; then
    die "установка не завершилась за $INSTALL_TIMEOUT с — разблокируйте iPhone и повторите"
fi
if [ "$rc" != 0 ]; then
    die "установка по транспорту $TRANSPORT не удалась (код $rc): проверьте, что iPhone разблокирован и включён режим разработчика"
fi

BANNER="$("$ROOT/scripts/gen-build-info.sh" --banner "$ROOT/App/Resources/build-info.json" 2>/dev/null || true)"
[ -n "$BANNER" ] && printf '==> %s\n' "$BANNER"
printf '==> Stead установлен — откройте его на телефоне\n'
