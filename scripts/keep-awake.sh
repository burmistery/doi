#!/usr/bin/env bash
# Держит экран телефона включённым, пока идёт прогон.
#
# Зачем: iOS блокирует телефон по бездействию через 30 с – 2 мин, а на
# заблокированном экране среда Stead приостанавливается и кейсы падают не
# из-за кода. Вместо того чтобы держать код разблокировки, скрипт раз в
# N секунд посылает безобидное касание в строку состояния: касание сбрасывает
# таймер автоблокировки и ничего не нажимает в приложении.
#
#   ./scripts/keep-awake.sh                 касание раз в 25 с, до Ctrl-C
#   ./scripts/keep-awake.sh --every 15      чаще
#   ./scripts/keep-awake.sh --for 900       сам остановится через 15 минут
#
# Переменные: DEVCHECK (путь к devcheck.py), STEAD_TAP_X, STEAD_TAP_Y —
# координаты касания в долях панели. По умолчанию левый верхний угол
# (0.04, 0.015): это строка состояния, там нет кнопок приложения.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEVCHECK="${DEVCHECK:-$ROOT/scripts/devcheck.py}"
EVERY=25
FOR=0
X="${STEAD_TAP_X:-0.04}"
Y="${STEAD_TAP_Y:-0.015}"

while [ $# -gt 0 ]; do
    case "$1" in
        --every) EVERY="${2:?нужно число секунд}"; shift 2 ;;
        --for) FOR="${2:?нужно число секунд}"; shift 2 ;;
        -h|--help) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "неизвестный аргумент: $1" >&2; exit 2 ;;
    esac
done

# Режим устройства: без allow к телефону нельзя вовсе (scripts/device_gate.py).
python3 "$ROOT/scripts/device_gate.py" require scripts/keep-awake.sh "$@" || exit $?

[ -x "$DEVCHECK" ] || [ -f "$DEVCHECK" ] || { echo "нет $DEVCHECK" >&2; exit 1; }

started=$(date +%s)
ticks=0
trap 'printf "\nкасаний: %d, работали %d с\n" "$ticks" "$(( $(date +%s) - started ))"; exit 0' INT TERM

printf 'держу экран: касание (%s, %s) раз в %s с, Ctrl-C — стоп\n' "$X" "$Y" "$EVERY"

while :; do
    if "$DEVCHECK" tap "$X" "$Y" >/dev/null 2>&1; then
        ticks=$((ticks + 1))
    else
        # Телефон мог отвалиться по USB — не выходим молча, пишем и пробуем снова.
        printf '%s телефон не ответил на касание, повторю\n' "$(date +%H:%M:%S)" >&2
    fi
    if [ "$FOR" -gt 0 ] && [ $(( $(date +%s) - started )) -ge "$FOR" ]; then
        printf '\nкасаний: %d, время вышло (%d с)\n' "$ticks" "$FOR"
        exit 0
    fi
    sleep "$EVERY"
done
