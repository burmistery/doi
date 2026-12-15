#!/usr/bin/env bash
# Прогон проверок SteadCore: быстрый набор и полный.
#
#   ./scripts/test.sh --fast    юнит-тесты ядра без сборки приложения (цель ≤90 с)
#   ./scripts/test.sh           полный: тесты ядра + сборка iOS-приложения
#                               (перед push в develop и перед установкой на телефон)
#   ./scripts/test.sh --full    то же, что без аргументов
#   ./scripts/test.sh --fast --filter PullRetryTests
#                               остальные аргументы уходят в `swift test`
#
# Зачем два набора: типичная правка проверяется минутами (--fast), полный со
# сборкой приложения — перед push в develop и перед установкой. Цифры и замеры по фазам —
# docs/dev.md.
#
# Фазы печатаются отдельно (сборка / тесты / приложение): видно, что именно
# выросло в следующий раз, и не надо гадать.
#
# On Linux the Swift toolchain's libFoundationNetworking is built against
# Ubuntu's libcurl symbol versions; Fedora's libcurl exports different ones, so
# the linker needs --allow-shlib-undefined. XCTest links that library anyway,
# even though the tests never make network calls.
#
# SWIFT_BIN lets you point at a locally unpacked toolchain, e.g.
#   SWIFT_BIN=$HOME/.local/swift/usr/bin ./scripts/test.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# Сборка в основном дереве владельца — боту отказ, владельцу предупреждение.
"$ROOT/scripts/guard-main-build.sh"

usage() {
    sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
}

MODE=full
while [ $# -gt 0 ]; do
    case "$1" in
        --fast) MODE=fast; shift ;;
        --full) MODE=full; shift ;;
        -h|--help) usage; exit 0 ;;
        *) break ;;
    esac
done

if [ -n "${SWIFT_BIN:-}" ]; then
    export PATH="$SWIFT_BIN:$PATH"
fi

# Страж сборки в основном дереве владельца: без телефона и без Swift.
"$ROOT/scripts/test-guard-main-build.sh"

case "$(uname -s)" in
    Linux) SWIFT_FLAGS=(-Xlinker --allow-shlib-undefined) ;;
    *)     SWIFT_FLAGS=() ;;
esac

now_ms() { date +%s%3N; }
# Миллисекунды → «12,345» (запятая — как в русском выводе остальных скриптов).
secs() { echo "$(( ($2 - $1) / 1000 )),$(printf '%03d' $(( ($2 - $1) % 1000 )))"; }

LOG="$(mktemp -t stead-test-XXXXXX.log)"
trap 'rm -f "$LOG"' EXIT

cd "$ROOT"

# 0. Журнал изменений и правило Conventional Commits — быстро, до Swift.
if command -v python3 >/dev/null 2>&1; then
    python3 "$ROOT/scripts/check-changelog"
    python3 "$ROOT/scripts/test-changelog.py"
fi

START="$(now_ms)"

# 0a. Гостевые скрипты (снапшоты containerd и протокол заморозки) — на стабах,
#     без гостя и Swift; быстро. Ошибка — стоп до сборки.
echo "== фаза: гостевые скрипты (scripts/test-snapshots-freeze.sh)"
"$ROOT/scripts/test-snapshots-freeze.sh"

# 1. Сборка тестового бинаря. Инкрементально: неизменённые модули не
#    пересобираются, поэтому тёплый прогон занимает секунды.
echo "== фаза: сборка (swift build --build-tests)"
BUILD_START="$(now_ms)"
./scripts/filter-noise.sh swift build --build-tests "${SWIFT_FLAGS[@]}"
BUILD_END="$(now_ms)"

# 2. Запуск без пересборки: `--skip-build` гарантирует, что проверяется ровно
#    тот бинарь, который собрали выше.
echo "== фаза: тесты (swift test --skip-build)"
TEST_START="$(now_ms)"
./scripts/filter-noise.sh swift test --skip-build "${SWIFT_FLAGS[@]}" "$@" | tee "$LOG"
TEST_END="$(now_ms)"

# 3. Тесты действительно выполнились: зелёный прогон без единого теста — не
#    проверка. Ловим и «нет итоговой строки», и «ноль пройденных кейсов».
if ! grep -Eq "Executed [0-9]+ tests?, with 0 failures" "$LOG"; then
    echo "ОШИБКА: в логе нет итоговой строки XCTest — тесты не выполнялись" >&2
    exit 1
fi
CASES="$(grep -c "^Test Case '.*' passed" "$LOG" || true)"
if [ "${CASES:-0}" -lt 1 ]; then
    echo "ОШИБКА: ни один тест не прошёл — пустой набор не считается проверкой" >&2
    exit 1
fi
SUITES="$(grep -c "^Test Suite '.*' passed" "$LOG" || true)"

APP_SECONDS=""
if [ "$MODE" = full ]; then
    # 4. Приложение: тесты ядра не ловят поломку в App/ — его собирает xtool.
    #    Без инструмента или образов сборка невозможна, и это говорится вслух,
    #    а не замалчивается: иначе «полный набор» врёт про проверенность.
    XTOOL_BIN="${XTOOL:-$HOME/.local/bin/xtool}"
    missing=""
    [ -x "$XTOOL_BIN" ] || missing="нет $XTOOL_BIN"
    [ -n "$(ls -A "$ROOT/App/Frameworks" 2>/dev/null)" ] \
        || missing="${missing:+$missing; }нет App/Frameworks (./scripts/fetch-engine.sh)"
    [ -f "$ROOT/App/Resources/initramfs-virt" ] \
        || missing="${missing:+$missing; }нет App/Resources/initramfs-virt (./scripts/prepare-guest.sh)"
    if [ -n "$missing" ]; then
        echo "ОШИБКА: полный набор невозможен — $missing" >&2
        echo "Тесты ядра прошли (лог выше). Быстрая проверка: ./scripts/test.sh --fast" >&2
        exit 3
    fi
    echo "== фаза: приложение (./scripts/ios.sh build)"
    APP_START="$(now_ms)"
    ./scripts/ios.sh build
    APP_END="$(now_ms)"
    APP_SECONDS="$(secs "$APP_START" "$APP_END")"
fi

END="$(now_ms)"
echo
echo "== итог: набор ${MODE}, тестов ${CASES} в ${SUITES} наборах, падений 0"
echo "   сборка    $(secs "$BUILD_START" "$BUILD_END") с"
echo "   тесты     $(secs "$TEST_START" "$TEST_END") с"
[ -n "$APP_SECONDS" ] && echo "   приложение ${APP_SECONDS} с" || true
echo "   всего     $(secs "$START" "$END") с"
