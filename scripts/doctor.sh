#!/usr/bin/env bash
# Печатает, можно ли собрать проект на этой машине.
# Запускать на macOS: ./scripts/doctor.sh
set -uo pipefail

ok()   { printf '  ✓ %s\n' "$1"; }
warn() { printf '  ! %s\n' "$1"; }
bad()  { printf '  ✗ %s\n' "$1"; }

echo "Stead — проверка окружения"

if [ "$(uname -s)" != "Darwin" ]; then
    bad "это не macOS ($(uname -s)); собирать iOS-приложение здесь нельзя"
    echo
    echo "Варианты: macOS-раннер в CI или Mac в аренду. Ядро и тесты работают везде:"
    echo "  ./scripts/test.sh"
    exit 0
fi

echo "Система:"
sw_vers -productVersion | awk '{ if ($1+0 >= 15.3) ok("macOS " $1); else bad("macOS " $1 " — нужно 15.3 или новее") }'
ARCH="$(uname -m)"
ok "архитектура $ARCH"

echo "Xcode:"
if command -v xcodebuild >/dev/null 2>&1; then
    VERSION="$(xcodebuild -version 2>/dev/null | head -1 | awk '{print $2}')"
    if [ -n "$VERSION" ]; then
        MAJOR="${VERSION%%.*}"
        if [ "$MAJOR" -ge 16 ]; then
            ok "Xcode $VERSION"
        else
            warn "Xcode $VERSION — проект ждёт 16.4 или новее"
        fi
    else
        bad "xcodebuild не отвечает; возможно, не принята лицензия (sudo xcodebuild -license accept)"
    fi
else
    bad "xcodebuild не найден: установите Xcode из App Store"
fi

echo "Инструменты:"
if command -v xcodegen >/dev/null 2>&1; then
    ok "xcodegen $(xcodegen --version 2>/dev/null | awk '{print $NF}')"
else
    warn "xcodegen не установлен: brew install xcodegen"
fi

echo "Место на диске:"
FREE_GB="$(df -g / 2>/dev/null | awk 'NR==2 {print $4}')"
if [ -n "${FREE_GB:-}" ]; then
    if [ "${FREE_GB:-0}" -ge 25 ]; then
        ok "${FREE_GB} ГБ свободно"
    else
        warn "${FREE_GB} ГБ свободно — Xcode и сборка просят около 25"
    fi
fi

echo
echo "Дальше: xcodegen generate && open Stead.xcodeproj"
