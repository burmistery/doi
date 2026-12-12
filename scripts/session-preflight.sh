#!/usr/bin/env bash
# Дешёвая идемпотентная подготовка любого захода в цикле Stead.
#
# Зачем: после падения захода на рабочем столе остаётся грязь — осиротевший
# держатель экрана (keep-awake), разблокированный телефон, чужие незакоммиченные
# файлы. Этот скрипт за пару секунд приводит окружение в известное состояние и
# печатает, что вокруг происходит. Репозиторий не меняет, всегда возвращает 0.
#
#   ./scripts/session-preflight.sh            полная проверка
#   ./scripts/session-preflight.sh --no-shot  без снимка экрана (быстро)
#   ./scripts/session-preflight.sh --no-kill  ничего не снимать, только смотреть
#
# Переменные: PREFLIGHT_SHOT (по умолчанию /tmp/preflight.png),
#             PREFLIGHT_ACTIVE_MIN (окно «идёт прогон», по умолчанию 5 минут),
#             STEAD_WATCHDOG_PAUSE_FILE (файл паузы, по умолчанию /tmp/watchdog.pause).
#
# Пауза: если файл /tmp/watchdog.pause существует, телефон не трогаем вовсе (ни
# снимков, ни нажатий) — так человек говорит «я сам пользуюсь телефоном».
#
# Код возврата всегда 0: префлайт — это диагностика, а не ворота.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEVCHECK="${DEVCHECK:-$ROOT/scripts/devcheck.py}"
SHOT="${PREFLIGHT_SHOT:-/tmp/preflight.png}"
ACTIVE_MIN="${PREFLIGHT_ACTIVE_MIN:-5}"
PAUSE_FILE="${STEAD_WATCHDOG_PAUSE_FILE:-/tmp/watchdog.pause}"
DO_SHOT=1
DO_KILL=1

usage() {
    awk 'NR > 1 { if ($0 ~ /^set /) exit; sub(/^# ?/, ""); print }' "$0"
}

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --no-shot) DO_SHOT=0; shift ;;
        --no-kill) DO_KILL=0; shift ;;
        *) usage; echo; echo "неизвестный аргумент: $1 (аргумент проигнорирован)"; exit 0 ;;
    esac
done

say() { printf '%s\n' "$*"; }
hdr() { printf '\n— %s\n' "$*"; }

say "префлайт Stead: $(date '+%Y-%m-%d %H:%M:%S %Z')  ($ROOT)"

# Настоящие процессы по имени в начале командной строки: себя и предков не берём,
# иначе в список попадают чужие оболочки, где это слово просто упомянуто в тексте
# команды (например, `pgrep -af keep-awake` у соседнего воркера).
proc_pids() {
    python3 - "$1" <<'PY'
import os, subprocess, sys
pat = sys.argv[1]
raw = subprocess.run(["pgrep", "-f", pat], capture_output=True, text=True).stdout.split()
anc, p = set(), os.getpid()
while p and p > 1:
    anc.add(p)
    try:
        with open("/proc/%d/stat" % p) as f:
            p = int(f.read().rsplit(")", 1)[1].split()[1])
    except Exception:
        break
for item in raw:
    try:
        pid = int(item)
    except ValueError:
        continue
    if pid in anc:
        continue
    try:
        with open("/proc/%d/cmdline" % pid, "rb") as f:
            toks = [t.decode("utf8", "replace") for t in f.read().split(b"\0") if t]
    except Exception:
        continue
    if toks and pat in " ".join(toks[:2]):
        print(pid)
PY
}

keep_pids() { proc_pids keep-awake; }
proc_line() { tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null | cut -c1-100; }

# 1. Что с репозиторием. Только чтение: ничего не коммитим, не прячем.
hdr "репозиторий"
dirty="$(git -C "$ROOT" status --porcelain 2>/dev/null)"
if [ -z "$dirty" ]; then
    say "  рабочее дерево чистое"
else
    say "  изменено файлов: $(printf '%s\n' "$dirty" | wc -l | tr -d ' ')"
    printf '%s\n' "$dirty" | sed 's/^/    /'
fi

# 2. Кто держит экран и кто вообще работает с телефоном.
hdr "процессы"
holders="$(keep_pids | tr '\n' ' ' | sed 's/ $//')"
if [ -n "$holders" ]; then
    for p in $holders; do say "  keep-awake: pid=$p $(proc_line "$p")"; done
else
    say "  keep-awake не запущен"
fi
dcs="$(proc_pids devcheck | tr '\n' ' ' | sed 's/ $//')"
if [ -n "$dcs" ]; then
    for p in $dcs; do say "  devcheck:   pid=$p $(proc_line "$p")"; done
else
    say "  devcheck не запущен"
fi

# Свежие снимки — признак того, что прямо сейчас кто-то проверяет кейсы.
fresh="$(find "$ROOT/docs/ux" -name '*.png' -type f -newermt "-${ACTIVE_MIN} minutes" 2>/dev/null | head -5)"

# 3. Снять зависшие держатели экрана — только если прогона не видно.
hdr "уборка держателей экрана"
if [ "$DO_KILL" -eq 0 ]; then
    say "  --no-kill: не трогаю"
elif [ -z "$holders" ]; then
    say "  нечего снимать"
elif [ -n "$fresh" ]; then
    say "  идёт прогон: свежие снимки за последние ${ACTIVE_MIN} мин, keep-awake не трогаю"
    printf '%s\n' "$fresh" | sed 's/^/    /'
else
    for p in $holders; do kill "$p" 2>/dev/null; done
    sleep 1
    left="$(keep_pids | tr '\n' ' ' | sed 's/ $//')"
    if [ -n "$left" ]; then
        say "  снять не удалось, ещё живы: $left"
    else
        say "  снял осиротевший keep-awake, pid=${holders// /, }"
    fi
fi

# 4. Состояние устройства: снимок, размер и имя файла.
hdr "устройство"
if [ -f "$PAUSE_FILE" ]; then
    say "  пауза от человека ($PAUSE_FILE): $(head -1 "$PAUSE_FILE" 2>/dev/null)"
    say "  телефон не трогаю: ни снимков, ни нажатий"
elif [ "$DO_SHOT" -eq 0 ]; then
    say "  --no-shot: снимок не делаю"
elif [ ! -x "$DEVCHECK" ] && [ ! -f "$DEVCHECK" ]; then
    say "  нет $DEVCHECK — снимок пропущен"
else
    if timeout 60 "$DEVCHECK" shot "$SHOT" >/dev/null 2>&1 && [ -f "$SHOT" ]; then
        size=$(stat -c %s "$SHOT" 2>/dev/null || echo 0)
        say "  снимок: $SHOT ($((size / 1024)) КБ, $(date -r "$SHOT" '+%H:%M:%S'))"
        if [ "$size" -lt 60000 ]; then
            say "  экран, похоже, погашен (снимок почти пустой)"
        else
            say "  экран активен — смотреть $SHOT"
        fi
    else
        say "  телефон не ответил на снимок (USB? devmode? pymobiledevice3?)"
    fi
fi

hdr "итог"
say "  префлайт закончен, репозиторий не изменён"
exit 0
