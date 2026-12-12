#!/usr/bin/env bash
# Собирает, подписывает (вместе с dylib движка), ставит и запускает приложение.
#
# Зачем свой цикл вместо `xtool dev run`: xtool подписывает только основной
# бандл, а QEMU лежит отдельными dylib'ами. iOS убивает приложение без
# объяснений, если хоть одна вложенная библиотека не подписана, поэтому
# подпись делается через rcodesign рекурсивно.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/App"
IDENTITY="${STEAD_IDENTITY:-$HOME/xtool-identity/identity.pem}"
PROFILE="${STEAD_PROFILE:-$HOME/xtool-identity/embedded.mobileprovision}"
ENTITLEMENTS="${STEAD_ENTITLEMENTS:-$HOME/xtool-identity/entitlements.plist}"
BUNDLE="${STEAD_BUNDLE_ID:-XTL-GNWR3RGYB2.dev.stead.app}"
RC="${STEAD_RCODESIGN:-$HOME/.local/bin/rcodesign}"
XTOOL="${XTOOL:-$HOME/.local/bin/xtool}"
PMD3="${PMD3:-$HOME/.local/pymd3/bin/pymobiledevice3}"

[ -f "$IDENTITY" ] || { echo "нет identity: $IDENTITY" >&2; exit 1; }
[ -f "$PROFILE" ] || { echo "нет профиля: $PROFILE" >&2; exit 1; }
[ -f "$ENTITLEMENTS" ] || { echo "нет entitlements: $ENTITLEMENTS" >&2; exit 1; }

echo "==> сборка"
"$ROOT/scripts/ios.sh" build

BUNDLE_DIR="$(ls -d "$APP"/xtool/*.app 2>/dev/null | head -1)"
[ -n "$BUNDLE_DIR" ] || { echo "нет собранного .app" >&2; exit 1; }
cp "$PROFILE" "$BUNDLE_DIR/embedded.mobileprovision"

echo "==> подпись (рекурсивно, вместе с dylib)"
"$RC" sign --pem-file "$IDENTITY" -e "$ENTITLEMENTS" "$BUNDLE_DIR" >/dev/null

echo "==> упаковка ipa"
rm -rf /tmp/stead-pkg && mkdir -p /tmp/stead-pkg/Payload
cp -R "$BUNDLE_DIR" /tmp/stead-pkg/Payload/
mkdir -p "$ROOT/dist"
(cd /tmp/stead-pkg && zip -qry "$ROOT/dist/Stead.ipa" Payload)

echo "==> установка"
# xtool install без устройства виснет навсегда: нет таймаута и нет ошибки.
# Проверяем, что телефон вообще виден по USB, и ограничиваем установку.
if ! "$PMD3" usbmux list 2>/dev/null | grep -qi '"ConnectionType": *"usb"'; then
    echo "ОШИБКА: телефон не виден по USB. Разблокируй его, подключи кабель," >&2
    echo "проверь: $PMD3 usbmux list   (и: systemctl start usbmuxd)" >&2
    exit 4
fi
INSTALL_TIMEOUT="${INSTALL_TIMEOUT:-1200}"
set +e
timeout "$INSTALL_TIMEOUT" "$XTOOL" install --usb "$ROOT/dist/Stead.ipa" 2>&1 | tail -1
install_rc="${PIPESTATUS[0]}"
set -e
if [ "$install_rc" = "124" ]; then
    echo "ОШИБКА: установка не завершилась за $INSTALL_TIMEOUT с." >&2
    echo "Обычно это заблокированный экран: разблокируй телефон и повтори." >&2
    exit 5
fi
if [ "$install_rc" != "0" ]; then
    echo "ОШИБКА: xtool install вернул код $install_rc" >&2
    exit 6
fi

# Запуск по умолчанию НЕ делаем: приложение открывается на телефоне и мешает
# пользователю. Установка считается успешной, когда xtool сообщил об успехе и
# бандл виден устройству. Запускать — только для тестирования:
#   STEAD_LAUNCH=1 ./scripts/deploy-signed.sh
if [ "${STEAD_LAUNCH:-0}" != "1" ]; then
    echo "==> установлено; не запускаю (запуск: STEAD_LAUNCH=1 $0 или ./scripts/ios.sh launch)"
    exit 0
fi

echo "==> запуск"
sleep 1
"$PMD3" developer dvt launch "$BUNDLE" 2>&1 | grep -v "Trying again" | tail -1
sleep 8

PID="$("$PMD3" developer dvt process-id-for-bundle-id "$BUNDLE" 2>/dev/null | tail -1)"
if [ -n "${PID:-}" ] && [ "$PID" != "0" ]; then
    echo "==> живёт, pid $PID"
else
    echo "==> процесс не найден: приложение упало сразу после запуска" >&2
    exit 2
fi