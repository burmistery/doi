#!/usr/bin/env bash
# Собирает iOS-приложение на Linux через xtool.
#
# xtool не скачивает SDK сам: нужен путь к Xcode.xip, Xcode.app или
# darwin.xtoolsdk. Один раз:
#
#   xtool sdk install ~/Downloads/Xcode_26.xip
#
# Дальше:
#
#   ./scripts/build-ios.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
XTOOL="${XTOOL:-$HOME/.local/bin/xtool}"

# Сборка в основном дереве владельца — боту отказ, владельцу предупреждение.
"$ROOT/scripts/guard-main-build.sh"

# xtool ищет swiftc в PATH; локальный тулчейн не всегда там.
if [ -d "$HOME/.local/swift/usr/bin" ]; then
    export PATH="$HOME/.local/swift/usr/bin:$PATH"
fi

if [ ! -x "$XTOOL" ]; then
    cat >&2 <<'MSG'
xtool не найден. Установка:

  curl -L -o ~/.local/bin/xtool \
    https://github.com/xtool-org/xtool/releases/download/1.24.0/xtool-x86_64.AppImage
  chmod +x ~/.local/bin/xtool

Затем один раз добавь iOS SDK (нужен Xcode.xip с developer.apple.com,
бесплатного Apple ID достаточно):

  xtool sdk install ~/Downloads/Xcode_26.xip
MSG
    exit 1
fi

STATUS="$("$XTOOL" sdk status 2>&1 || true)"
if printf '%s' "$STATUS" | grep -qi "not installed"; then
    echo "iOS SDK не установлен: $STATUS" >&2
    echo "Сначала: $XTOOL sdk install <путь к Xcode.xip>" >&2
    exit 1
fi

cd "$ROOT"
"$ROOT/scripts/gen-build-info.sh"
cd "$ROOT/App"
echo "==> xtool dev build"
"$ROOT/scripts/filter-noise.sh" "$XTOOL" dev build "$@"
