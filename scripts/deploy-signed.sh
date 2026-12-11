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
"$XTOOL" install --usb "$ROOT/dist/Stead.ipa" 2>&1 | tail -1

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