#!/usr/bin/env bash
# Тесты SteadCore на Linux (macOS: swift test из корня).
#   ./scripts/test.sh          — весь пакет
#   ./scripts/test.sh --fast   — только быстрые тесты ядра
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [ -d "$HOME/.local/swift/usr/bin" ]; then
    export PATH="$HOME/.local/swift/usr/bin:$PATH"
fi
cd "$ROOT"
"$ROOT/scripts/fetch-packages.sh"
"$ROOT/scripts/gen-config.sh"
if [ "${1:-}" = "--fast" ]; then
    exec swift test --filter SteadCoreTests
fi
exec swift test
