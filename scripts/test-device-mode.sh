#!/usr/bin/env bash
# Тесты режима устройства — без телефона, без Swift, без сети.
#
# Проверяется механизм, а не обещание: файл ~/.hermes/stead-device-mode решает,
# кому можно к iPhone. Все проверки идут на подставных файле режима и журнале
# (STEAD_DEVICE_MODE_FILE / STEAD_DEVICE_LOG), настоящий телефон не нужен.
#
# Что проверяется:
#   1) при off каждая точка входа отказывает: код 2, дословное сообщение,
#      строка в журнале со скриптом и карточкой;
#   2) при allow гейт пропускает и вызов доходит до pymobiledevice3;
#   3) auto: 22:00 — запрет, 02:00 — разрешено (время подменяется STEAD_DEVICE_NOW);
#   4) обхода нет: STEAD_ALLOW_RAW_HID=1 и STEAD_DEVICE_OK=1 запрет не отменяют;
#   5) непонятное значение в файле и отсутствие файла = off;
#   6) ios.sh build при off работает (сборка телефон не трогает), install — нет.
#
# Запускается из scripts/test.sh, отдельно — ./scripts/test-device-mode.sh
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1

if ! command -v python3 >/dev/null 2>&1; then
    echo "python3 нет: тесты режима устройства пропущены (гейт написан на python)" >&2
    exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

MODE="$TMP/mode"
LOG="$TMP/refusals.log"
export STEAD_DEVICE_MODE_FILE="$MODE"
export STEAD_DEVICE_LOG="$LOG"
export HERMES_KANBAN_TASK="t_selftest"

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$*"; }

set_mode() { printf '%s\n' "$1" > "$MODE"; }
log_lines() { if [ -f "$LOG" ]; then wc -l < "$LOG"; else echo 0; fi; }

# Отказ: код 2, сообщение с подсказкой, свежая строка журнала со скриптом и карточкой.
refuse() {
    local who=$1
    shift
    local before after out code tail_line
    before=$(log_lines)
    out=$(timeout 180 "$@" 2>&1)
    code=$?
    after=$(log_lines)
    if [ "$code" -ne 2 ]; then
        fail "$who: код $code вместо 2 — $(printf '%s' "$out" | head -1)"
        return
    fi
    case "$out" in
        *"Устройство отключено"*) ;;
        *) fail "$who: нет сообщения об отказе — $(printf '%s' "$out" | head -2 | tr '\n' ' ')"; return ;;
    esac
    case "$out" in
        *"echo allow > ~/.hermes/stead-device-mode"*) ;;
        *) fail "$who: в отказе нет подсказки, как включить"; return ;;
    esac
    if [ "$after" -le "$before" ]; then
        fail "$who: отказ не записан в журнал"
        return
    fi
    tail_line=$(tail -1 "$LOG")
    case "$tail_line" in
        *"script=$who"*) ;;
        *) fail "$who: в журнале нет script=$who — $tail_line"; return ;;
    esac
    case "$tail_line" in
        *"task=t_selftest"*) ;;
        *) fail "$who: в журнале нет карточки — $tail_line"; return ;;
    esac
    pass "off: $who — отказ (код 2, журнал, карточка)"
}

# Гейт пропустил: код не 2 и нет сообщения об отказе.
passed_gate() {
    local who=$1
    shift
    local out code
    out=$(timeout 180 "$@" 2>&1)
    code=$?
    if [ "$code" -eq 2 ] || printf '%s' "$out" | grep -q "Устройство отключено"; then
        fail "$who: отказ при разрешённом режиме — $(printf '%s' "$out" | head -1)"
        return
    fi
    pass "$who: гейт пропустил (код $code)"
    LAST_OUT="$out"
}

echo "== 1. off: каждая точка входа отказывает"
set_mode off

refuse scripts/devcheck.py ./scripts/devcheck.py unlock 1234
refuse scripts/devcheck.py ./scripts/devcheck.py tap 0.5 0.35
refuse scripts/devcheck.py ./scripts/devcheck.py a11y
refuse scripts/devcheck.py ./scripts/devcheck.py shot
refuse scripts/devcheck.py ./scripts/devcheck.py log
refuse scripts/devcheck.py ./scripts/devcheck.py launch
refuse scripts/devcheck.py ./scripts/devcheck.py press home
refuse scripts/devcheck.py ./scripts/devcheck.py key backspace
refuse scripts/devcheck.py ./scripts/devcheck.py kill
refuse scripts/devcheck.py ./scripts/devcheck.py backup "$TMP/backup.img"
refuse scripts/qa-walk.py ./scripts/qa-walk.py run docs/qa/routes/stead-map.route
refuse scripts/qa-background.sh ./scripts/qa-background.sh
refuse scripts/keep-awake.sh ./scripts/keep-awake.sh --for 1
refuse scripts/session-preflight.sh ./scripts/session-preflight.sh --no-shot
refuse scripts/watchdog.sh ./scripts/watchdog.sh --dry-run
refuse scripts/deploy-signed.sh ./scripts/deploy-signed.sh
refuse scripts/logs-env-check.sh ./scripts/logs-env-check.sh before
refuse scripts/guest-snapshot.py ./scripts/guest-snapshot.py "$TMP/snap.img"
# background20.sh в репозитории без бита исполнения — запускаем через bash.
refuse scripts/measure/background20.sh bash ./scripts/measure/background20.sh "$TMP/bg.log"
refuse scripts/measure/pause-resume.sh ./scripts/measure/pause-resume.sh "$TMP/meas"
refuse scripts/ios.sh ./scripts/ios.sh install /tmp/нет-такого.app
refuse scripts/ios.sh ./scripts/ios.sh launch
refuse scripts/ios.sh ./scripts/ios.sh doctor
refuse scripts/ios.sh ./scripts/ios.sh shot
refuse scripts/ios.sh ./scripts/ios.sh pid

# Скрипты с pymobiledevice3 в шапке требуют его интерпретатора; без него они не
# поднимутся вовсе — это про venv, а не про режим, поэтому честно пропускаем.
PYMD3_PY="$HOME/.local/pymd3/bin/python"
if [ -x "$PYMD3_PY" ]; then
    refuse scripts/a11y-state.py "$PYMD3_PY" scripts/a11y-state.py
    refuse scripts/measure/boot-ui.py "$PYMD3_PY" scripts/measure/boot-ui.py --out "$TMP/ui" --marks 1
    refuse scripts/measure/coldstart.py "$PYMD3_PY" scripts/measure/coldstart.py run 1 "$TMP/cold.tsv"
    refuse scripts/measure/guestboot.py "$PYMD3_PY" scripts/measure/guestboot.py "$TMP/gb"
else
    echo "skip scripts/a11y-state.py, scripts/measure/*.py: нет $PYMD3_PY" >&2
fi

echo "== 2. Нет файла режима и непонятное значение — тоже запрет"
rm -f "$MODE"
refuse scripts/devcheck.py ./scripts/devcheck.py pid
set_mode yes
refuse scripts/devcheck.py ./scripts/devcheck.py pid

echo "== 3. Обхода нет: переменные окружения запрет не отменяют"
set_mode off
STEAD_ALLOW_RAW_HID=1 STEAD_DEVICE_OK=1 refuse scripts/devcheck.py ./scripts/devcheck.py tap 0.5 0.35

echo "== 4. Приложение не трогают телефон: demo и сборка работают при off"
out=$(timeout 60 ./scripts/qa-walk.py demo 2>&1)
if [ $? -eq 0 ] && printf '%s' "$out" | grep -q "launch"; then
    pass "off: qa-walk.py demo печатает пример маршрута"
else
    fail "off: qa-walk.py demo не должен требовать телефона"
fi

FAKE_XTOOL="$TMP/xtool"
cat > "$FAKE_XTOOL" <<'FAKE'
#!/bin/sh
printf '%s\n' "$*" >> "${XTOOL_CALLS:-/dev/null}"
exit 0
FAKE
chmod +x "$FAKE_XTOOL"
export XTOOL_CALLS="$TMP/xtool.calls"
set_mode off
before=$(log_lines)
out=$(XTOOL="$FAKE_XTOOL" timeout 180 ./scripts/ios.sh build 2>&1)
code=$?
# Сборка при off — не отказ: гейт её не трогает, дальше xtool подставной, и
# падение после сборки (нет App/xtool/*.app) — не про режим. Проверяем ровно то,
# что обещано: отказ не выдан, xtool dev build вызван, в журнал ничего не легло.
if [ "$code" -eq 2 ] && printf '%s' "$out" | grep -q "Устройство отключено"; then
    fail "off: ios.sh build получил отказ режима — сборка не должна блокироваться"
elif ! grep -q "dev build" "$XTOOL_CALLS" 2>/dev/null; then
    fail "off: ios.sh build не дошёл до xtool dev build (код $code): $(printf '%s' "$out" | tail -2 | tr '\n' ' ')"
elif [ "$(log_lines)" -gt "$before" ]; then
    fail "off: ios.sh build записал отказ в журнал"
else
    pass "off: ios.sh build доходит до xtool dev build (гейт сборку не трогает)"
fi
if grep -q "install" "$XTOOL_CALLS" 2>/dev/null; then
    fail "off: ios.sh build не должен вызывать xtool install"
fi

echo "== 5. allow: запрет снимается файлом, без правки кода"
set_mode allow
before=$(log_lines)
FAKE_PMD3="$TMP/pmd3"
cat > "$FAKE_PMD3" <<'FAKE'
#!/bin/sh
printf '%s\n' "$*" >> "${PMD3_CALLS:-/dev/null}"
exit 0
FAKE
chmod +x "$FAKE_PMD3"
export PMD3_CALLS="$TMP/pmd3.calls"
out=$(PMD3="$FAKE_PMD3" timeout 60 ./scripts/devcheck.py tap 0.5 0.35 2>&1)
code=$?
if [ "$code" -eq 0 ] && grep -q "hid tap 0.5 0.35" "$PMD3_CALLS"; then
    pass "allow: devcheck.py дошёл до pymobiledevice3 (hid tap)"
else
    fail "allow: devcheck.py не дошёл до вызова (код $code): $(printf '%s' "$out" | tail -2 | tr '\n' ' ')"
fi
[ "$(log_lines)" -gt "$before" ] && fail "allow: отказ всё равно записан в журнал" || pass "allow: в журнал отказов ничего не пишется"

# Разрешение видно и детям: при allow гейт ставит STEAD_DEVICE_OK=1 — её читают
# вторичные проверки в скриптах. При off переменная не ставится (и не помогает).
probe=$(python3 -c 'import sys; sys.path.insert(0, "scripts"); import device_gate; device_gate.require_device_ok("probe"); print(device_gate.os.environ.get("STEAD_DEVICE_OK"))' 2>&1)
[ "$probe" = "1" ] && pass "allow: гейт выставляет STEAD_DEVICE_OK=1 для вторичных проверок" \
    || fail "allow: STEAD_DEVICE_OK не выставлен — $probe"

set_mode allow
passed_gate scripts/ios.sh env XTOOL="$FAKE_XTOOL" ./scripts/ios.sh launch
case "$LAST_OUT" in
    *"Устройство отключено"*) fail "allow: ios.sh launch получил отказ" ;;
esac

echo "== 6. auto: днём запрет, ночью разрешено"
set_mode auto
STEAD_DEVICE_NOW=22:00 refuse scripts/devcheck.py env STEAD_DEVICE_NOW=22:00 ./scripts/devcheck.py tap 0.5 0.35
STEAD_DEVICE_NOW=02:00 passed_gate scripts/devcheck.py env STEAD_DEVICE_NOW=02:00 PMD3="$FAKE_PMD3" ./scripts/devcheck.py tap 0.5 0.35

echo "== 7. Сборка при off проверена выше; журнал отказов читаем"
[ -s "$LOG" ] && pass "журнал отказов: $(wc -l < "$LOG") строк в $LOG" || fail "журнал отказов пуст"

printf '\nрежим устройства: %d проверок прошло, %d упало\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
