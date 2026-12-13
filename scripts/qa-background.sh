#!/usr/bin/env bash
# Проверка дефекта «сторож iOS убил приложение в фоне» (0x8BADF00D) на устройстве.
#
# Один прогон — весь пакет приёмки карточки t_885c5c44:
#   1) среда жива и вкладки переключаются (интерфейс отзывчив);
#   2) press home + 30 с: приложение не убито, гость стоит;
#   3) возврат: среда поднимается сама либо экран честно отказывает с кнопкой
#      повтора — «среда загружается · N с» бесконечно не висит;
#   4) маршрут stead-map — 0 провалов;
#   5) новых крэш-репортов с 0x8BADF00D после правки нет.
#
# Экран должен быть разблокирован: ./scripts/devcheck.py unlock "<код>".
# Код в скрипт не зашивается — он у пользователя.
set -uo pipefail

cd "$(dirname "$0")/.."
ROOT=$(pwd)
# Режим устройства: без allow к телефону нельзя вовсе (scripts/device_gate.py).
python3 "$ROOT/scripts/device_gate.py" require scripts/qa-background.sh "$@" || exit $?
STAMP=$(date +%Y%m%d-%H%M%S)
OUT="$ROOT/dist/qa/${STAMP}-background"
mkdir -p "$OUT"
REPORT="$OUT/qa.md"

FAILED=0
pass() { echo "PASS  $*" | tee -a "$REPORT"; }
fail() { echo "FAIL  $*" | tee -a "$REPORT"; FAILED=$((FAILED + 1)); }
note() { echo "      $*" | tee -a "$REPORT"; }

dc() { ./scripts/devcheck.py "$@"; }

# Готовность среды — по активной кнопке «Запустить», а не по отсутствию
# подписи «среда загружается»: в состоянии отказа подписи нет («среда не
# поднялась»), и прежняя проверка считала мёртвый движок готовым — прогон
# проходил 6/6 PASS на среде, к которой не уходило ни одного запроса.
env_ready() {
    dc a11y > "$OUT/a11y-ready.txt" 2>/dev/null
    grep -q "Запустить, Button" "$OUT/a11y-ready.txt" \
        && ! grep -q "Запустить, Button, Not Enabled" "$OUT/a11y-ready.txt"
}

wait_env_ready() {
    local limit=${1:-180} waited=0
    while [ "$waited" -lt "$limit" ]; do
        env_ready && return 0
        sleep 3
        waited=$((waited + 3))
    done
    return 1
}

# Ждёт подпись в дереве доступности. a11y отдаёт предыдущий экран, поэтому
# читаем дважды с паузой.
wait_for_label() {
    local label=$1 limit=${2:-40} waited=0
    while [ "$waited" -lt "$limit" ]; do
        dc a11y > "$OUT/a11y.txt" 2>/dev/null
        if grep -qF "$label" "$OUT/a11y.txt"; then return 0; fi
        sleep 2
        waited=$((waited + 2))
    done
    return 1
}

echo "# Проверка фона и сторожа iOS — $STAMP" | tee -a "$REPORT"

echo "## Устройство и сборка"
dc doctor 2>&1 | tail -5 | tee -a "$REPORT"
dc shot "$OUT/01-start.png" >/dev/null 2>&1
PID_BEFORE=$(dc pid 2>/dev/null | tail -1)
note "pid приложения: ${PID_BEFORE:-?}"

if ! dc a11y 2>/dev/null | grep -q "Контейнеры, Header"; then
    dc launch >/dev/null 2>&1
    sleep 5
fi

# --- 1. Вкладки переключаются, пока среда грузится ---------------------------
echo "## 1. Интерфейс отзывчив"
if dc a11y 2>/dev/null | grep -q "Docker загружается"; then
    note "на экране «Docker загружается» — проверяем тап именно в этом состоянии"
elif env_ready; then
    note "Docker уже готов (кнопка «Запустить» активна): тап проверяет обычное переключение вкладок"
else
    fail "Docker ни грузится, ни готов: нет ни «Docker загружается», ни активной «Запустить» — прогон шёл бы на мёртвом Docker"
fi
dc shot "$OUT/02-containers.png" >/dev/null 2>&1
T0=$(date +%s%N)
dc tap 0.375 0.945 >/dev/null 2>&1
if wait_for_label "Образы, Header" 20; then
    TAP_MS=$(( ( $(date +%s%N) - T0 ) / 1000000 ))
    pass "тап по вкладке «Образы» доходит за ${TAP_MS} мс"
    dc shot "$OUT/03-images.png" >/dev/null 2>&1
else
    fail "тап по вкладке «Образы» не дошёл за 20 с (a11y в $OUT/a11y.txt)"
fi
dc tap 0.125 0.945 >/dev/null 2>&1
wait_for_label "Контейнеры, Header" 20 || note "возврат на «Контейнеры» не подтверждён"

# --- 2. Фон 30 с ------------------------------------------------------------
echo "## 2. Фон"
dc press home >/dev/null 2>&1
sleep 30
PID_BG=$(dc pid 2>/dev/null | tail -1)
if [ -n "${PID_BG:-}" ] && [ "$PID_BG" != "0" ]; then
    pass "через 30 с в фоне приложение живо (pid $PID_BG)"
else
    fail "через 30 с в фоне приложения нет (pid=${PID_BG:-пусто}) — вероятно убито сторожем"
fi

# --- 3. Возврат ------------------------------------------------------------
echo "## 3. Возврат из фона"
RET0=$(date +%s)
dc launch >/dev/null 2>&1
dc shot "$OUT/04-return.png" >/dev/null 2>&1
if wait_for_label "Docker не поднялся" 60; then
    pass "экран честно сказал «Docker не поднялся» и позвал перезапустить Docker"
    dc a11y > "$OUT/a11y-failed.txt" 2>/dev/null
    grep -q "Перезапустить Docker" "$OUT/a11y-failed.txt" \
        && pass "кнопка повтора на месте" \
        || fail "кнопки повтора нет на экране отказа"
elif wait_for_label "Docker загружается" 3; then
    # Грузится (в том числе после автоматического перезапуска) — ждём не
    # подпись «Контейнеры», а активную кнопку «Запустить»: только она значит,
    # что демон ответил.
    if wait_env_ready 180; then
        pass "Docker поднялся за $(( $(date +%s) - RET0 )) с после возврата (кнопка «Запустить» активна)"
    else
        fail "Docker не поднялся за 180 с после возврата (a11y в $OUT/a11y-ready.txt)"
        dc shot "$OUT/05-stuck.png" >/dev/null 2>&1
    fi
elif env_ready; then
    pass "среда на экране уже готова через $(( $(date +%s) - RET0 )) с после возврата (кнопка «Запустить» активна)"
else
    fail "среда не готова и не грузится через $(( $(date +%s) - RET0 )) с после возврата"
    dc shot "$OUT/05-not-ready.png" >/dev/null 2>&1
fi
dc shot "$OUT/06-after-return.png" >/dev/null 2>&1

# --- 4. Среда отвечает ------------------------------------------------------
echo "## 4. Среда отвечает"
if timeout 60 ./scripts/devcheck.py api /version 2>/dev/null | tee "$OUT/api-version.txt" | grep -q "ApiVersion"; then
    pass "dockerd в госте отвечает"
else
    fail "dockerd в госте не ответил ($OUT/api-version.txt)"
fi

# --- 5. Маршрут ------------------------------------------------------------
echo "## 5. Маршрут stead-map"
if ./scripts/qa-walk.py run docs/qa/routes/stead-map.route --sheet > "$OUT/route.log" 2>&1; then
    pass "маршрут stead-map пройден без провалов ($OUT/route.log)"
else
    fail "маршрут stead-map с провалами ($OUT/route.log)"
fi

# --- 6. Крэши -------------------------------------------------------------
echo "## 6. Крэш-репорты"
./scripts/ios.sh crashes > "$OUT/crashes.log" 2>&1
NEW_IPS=$(grep -oE 'Stead-[0-9-]+\.ips' "$OUT/crashes.log" | sort -u | grep -v '2026-12-13-004023' || true)
if [ -z "$NEW_IPS" ]; then
    pass "новых .ips нет (единственный — прежний 2026-12-13-004023)"
else
    fail "новые крэш-репорты: $NEW_IPS"
    for f in $NEW_IPS; do
        grep -q "0x8BADF00D" "$ROOT/dist/crashes/$f" 2>/dev/null \
            && fail "$f — снова 0x8BADF00D" \
            || note "$f — другой тип падения, 0x8BADF00D нет"
    done
fi

echo
if [ "$FAILED" -eq 0 ]; then
    echo "ИТОГ: PASS — все пункты приёмки на устройстве пройдены. Отчёт: $REPORT"
else
    echo "ИТОГ: FAIL — провалов: $FAILED. Отчёт: $REPORT"
fi
echo "Teardown: ./scripts/devcheck.py press lock"
exit "$FAILED"
