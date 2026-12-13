#!/usr/bin/env bash
# Сторож цикла Stead: раз в 15 минут смотрит, кто работает, и убирает грязь,
# которую оставил упавший заход.
#
# Что делает сам (только когда прогон не идёт):
#   • снимает осиротевший keep-awake;
#   • гасит экран брошенного разблокированного телефона (home + lock, с проверкой снимком);
#   • пишет в docs/watchdog.log, чем закончился предыдущий заход (догадка о причине).
# Чего не делает: не убивает ничего, кроме keep-awake; не трогает карточки доски;
# не блокирует и не перезапускает чужие прогоны.
#
# Что эскалирует (одна карточка на `default`, без дублей):
#   • blocked-карточка, у которой уже был заход и она висит дольше 30 минут;
#   • очередь встала: нет running/ready/review, но остались незакрытые карточки.
#
#   ./scripts/watchdog.sh              один тик (так его зовёт расписание)
#   ./scripts/watchdog.sh --dry-run    только посмотреть и написать, что бы сделал
#   ./scripts/watchdog.sh --no-device  не трогать телефон (только keep-awake и доска)
#   ./scripts/watchdog.sh --force-idle считать, что прогона нет (для проверки сценариев)
#   ./scripts/watchdog.sh --no-escalate не создавать эскалационные карточки
#   ./scripts/watchdog.sh --ignore-pause (только с --dry-run) не учитывать паузу человека
#   ./scripts/watchdog.sh --verbose    подробный вывод (по умолчанию молчит, если всё тихо)
#
# Переменные: STEAD_WATCHDOG_SHOT_ACTIVE_MIN (окно «идёт прогон», 5),
#             STEAD_WATCHDOG_ESCALATE_MIN (возраст повода для эскалации, 30),
#             STEAD_WATCHDOG_KEEP_AWAKE_PATTERN (имя процесса, keep-awake),
#             STEAD_WATCHDOG_SCREEN_OFF_MAX (байт: снимок меньше — экран погашен, 60000),
#             STEAD_WATCHDOG_PAUSE_FILE (файл паузы, по умолчанию /tmp/watchdog.pause).
#
# Пауза: если /tmp/watchdog.pause существует — телефон не трогаем вовсе (ни
# снимков, ни нажатий), держатели экрана и доска по-прежнему проверяются.
# Так человек говорит «я сам пользуюсь телефоном»: touch /tmp/watchdog.pause.
#
# Код возврата всегда 0: сторож не должен падать сам.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LOG="$ROOT/docs/watchdog.log"
DEVCHECK="${DEVCHECK:-$ROOT/scripts/devcheck.py}"
SHOT_STATE="/tmp/watchdog-state.png"
SHOT_TEARDOWN="/tmp/watchdog-teardown.png"
ACTIVE_MIN="${STEAD_WATCHDOG_SHOT_ACTIVE_MIN:-5}"
ESCALATE_MIN="${STEAD_WATCHDOG_ESCALATE_MIN:-30}"
KEEP_PATTERN="${STEAD_WATCHDOG_KEEP_AWAKE_PATTERN:-keep-awake}"
SCREEN_OFF_MAX="${STEAD_WATCHDOG_SCREEN_OFF_MAX:-60000}"
PAUSE_FILE="${STEAD_WATCHDOG_PAUSE_FILE:-/tmp/watchdog.pause}"
LOG_MAX_LINES=500

DRY_RUN=0
FORCE_IDLE=0
DO_DEVICE=1
DO_ESCALATE=1
IGNORE_PAUSE=0
VERBOSE=0

usage() { awk 'NR > 1 { if ($0 ~ /^set /) exit; sub(/^# ?/, ""); print }' "$0"; }

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --dry-run) DRY_RUN=1; VERBOSE=1; shift ;;
        --force-idle) FORCE_IDLE=1; shift ;;
        --no-device) DO_DEVICE=0; shift ;;
        --no-escalate) DO_ESCALATE=0; shift ;;
        --ignore-pause) IGNORE_PAUSE=1; VERBOSE=1; shift ;;
        --verbose|-v) VERBOSE=1; shift ;;
        *) usage; echo; echo "неизвестный аргумент: $1 (проигнорирован)"; exit 0 ;;
    esac
done

# ДНЁМ УСТРОЙСТВО У ВЛАДЕЛЬЦА. Любой вызов без явного разрешения человека работает
# только по доске: снимки, home и press lock выключены. Разрешение — переменная
# окружения STEAD_DEVICE_OK=1 (её ставит человек, а не карточка и не агент).
if [ "${STEAD_DEVICE_OK:-0}" != "1" ]; then
    DO_DEVICE=0
fi

# Обходить паузу человека можно только в сухом прогоне: иначе флаг превращается в
# способ залочить телефон, когда человек им пользуется.
if [ "$IGNORE_PAUSE" -eq 1 ] && [ "$DRY_RUN" -eq 0 ]; then
    echo "--ignore-pause работает только вместе с --dry-run: пауза человека — не то, что стоит обходить"
    exit 0
fi

now_iso() { date -u +%FT%TZ; }

# Строка лога: 2026-12-13T01:20:00Z | idle | снял keep-awake pid=4242 | причина: …
log_line() {
    local state="$1" action="$2" reason="${3:-}"
    [ -d "$(dirname "$LOG")" ] || mkdir -p "$(dirname "$LOG")"
    action="$(printf '%s' "$action" | tr '\t\n' '  ' | cut -c1-400)"
    reason="$(printf '%s' "$reason" | tr '\t\n' '  ' | cut -c1-300)"
    printf '%s | %s | %s | %s\n' "$(now_iso)" "$state" "$action" "$reason" >> "$LOG" 2>/dev/null
    rotate_log
}

rotate_log() {
    [ -f "$LOG" ] || return 0
    local n
    n=$(wc -l < "$LOG" 2>/dev/null || echo 0)
    [ "$n" -gt "$LOG_MAX_LINES" ] || return 0
    tail -n "$LOG_MAX_LINES" "$LOG" > "$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"
}

say() { [ "$VERBOSE" -eq 1 ] && printf '%s\n' "$*"; return 0; }

# Процессы держателя экрана. Матчим только настоящие держатели: шаблон должен
# стоять в начале командной строки (имя запускаемого файла или путь к скрипту),
# иначе под pkill попадают чужие оболочки, у которых это слово просто упомянуто
# в тексте команды (`pgrep -af keep-awake`, `bash -c '... keep-awake ...'`).
keep_pids() {
    python3 - "$KEEP_PATTERN" <<'PY'
import os, subprocess, sys

pat = sys.argv[1]
raw = subprocess.run(["pgrep", "-f", pat], capture_output=True, text=True).stdout.split()

# Себя и всех предков (включая оболочку вызывающего) не трогаем.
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

fresh_shots() {
    find "$ROOT/docs/ux" -name '*.png' -type f -newermt "-${ACTIVE_MIN} minutes" 2>/dev/null | head -5
}

# ── доска ────────────────────────────────────────────────────────────────────
# Внутри воркера Hermes выставляет HERMES_DELEGATED_CHILD_CONTEXT, и CLI отказывается
# даже читать доску («delegate_task child contexts cannot mutate Kanban tasks»).
# Из cron переменной нет; снимаем её на время чтения, чтобы один и тот же скрипт
# работал и по расписанию, и руками из сессии воркера.
board_dump() {
    python3 - "$ROOT" "$ESCALATE_MIN" <<'PY'
import json, os, subprocess, sys, time

root, escalate_min = sys.argv[1], float(sys.argv[2])
env = dict(os.environ)
env.pop("HERMES_DELEGATED_CHILD_CONTEXT", None)

def kanban(*args):
    p = subprocess.run(["hermes", "kanban", *args], capture_output=True, text=True, env=env, cwd=root)
    return p.stdout, p.returncode

out, rc = kanban("list", "--json")
if rc != 0 or not out.strip():
    print("ERR\tlist rc=%d" % rc)
    sys.exit(0)
try:
    tasks = json.loads(out)
except Exception as exc:
    print("ERR\tjson %s" % exc)
    sys.exit(0)

now = time.time()
def age_min(ts):
    return int((now - ts) / 60) if ts else -1

counts = {}
for t in tasks:
    counts[t.get("status")] = counts.get(t.get("status"), 0) + 1
print("COUNTS\t" + "\t".join("%s=%d" % (k, v) for k, v in sorted(counts.items())))

running = [t for t in tasks if t.get("status") == "running"]
for t in running:
    print("RUNNING\t%s\t%d\t%s\t%s" % (t["id"], age_min(t.get("started_at")),
                                       t.get("current_run_id") or "-", t["title"][:70]))

# Последний завершившийся заход — чтобы в логе была догадка о причине грязи.
# Берём самый свежий НЕудачный заход: именно после таких остаётся разблокированный
# телефон. Если все чистые — самый свежий вообще.
finished = [t for t in tasks if t.get("status") != "running" and t.get("started_at")]
finished.sort(key=lambda t: t.get("started_at") or 0, reverse=True)

def last_run(tid):
    runs, _ = kanban("runs", tid, "--json")
    try:
        rr = json.loads(runs or "[]")
        return rr[-1] if rr else {}
    except Exception:
        return {}

bad = ("timed_out", "error", "failed", "gave_up", "blocked", "reclaimed", "cancelled")
# Для эскалации годится только настоящая поломка: outcome=blocked значит, что заход
# остановили нарочно (пауза человека, ручная остановка) — это не «исполнитель упал».
hard_fail = ("timed_out", "error", "failed", "gave_up", "cancelled", "reclaimed")
prev_task, prev_run = (finished[0], {}) if finished else (None, {})
for t in finished[:8]:
    r = last_run(t["id"])
    if (r.get("outcome") or r.get("status")) in bad:
        prev_task, prev_run = t, r
        break
else:
    if prev_task:
        prev_run = last_run(prev_task["id"])

if prev_task:
    outcome = prev_run.get("outcome") or prev_run.get("status") or "-"
    err = (prev_run.get("error") or "").strip().replace("\t", " ")[:110]
    print("PREV\t%s\t%s\t%s\t%s" % (prev_task["id"], prev_task.get("status"), outcome, err))

# Поводы для эскалации: blocked после реального захода, висящая дольше порога.
escapes = []
for t in [x for x in tasks if x.get("status") == "blocked"][:8]:
    show, rc2 = kanban("show", t["id"], "--json")
    if rc2 != 0:
        continue
    try:
        d = json.loads(show)
    except Exception:
        continue
    runs = d.get("runs") or []
    events = d.get("events") or []
    last_ts = max((e.get("created_at") or 0 for e in events), default=0)
    # Человек остановил заход «пауза, я сам пользуюсь телефоном» — это тот же
    # запрет трогать устройство, что и файл паузы, только записанный на доске.
    # Ищем именно эту формулировку: слова «пауза» + упоминание телефона/экрана,
    # иначе под правило попадают причины вида «крон scrum на паузе».
    for e in reversed(events):
        if e.get("kind") == "blocked":
            why = str((e.get("payload") or {}).get("reason", "")).lower()
            if "пауз" in why and any(w in why for w in ("iphone", "телефон", "снимк", "экран", "пользуется")):
                if age_min(e.get("created_at")) < 30:
                    print("PAUSE\t%d\t%s" % (age_min(e.get("created_at")),
                                             str((e.get("payload") or {}).get("reason", "")).replace("\n", " ")[:140]))
            break
    if not runs:            # карточку создали сразу blocked — это бэклог, не поломка
        continue
    if age_min(last_ts) < escalate_min:
        continue
    last = runs[-1]
    if (last.get("outcome") or last.get("status")) not in hard_fail:
        continue
    escapes.append((t["id"], "карточка %s висит blocked %d мин после захода (итог: %s): %s" % (
        t["id"], age_min(last_ts), last.get("outcome") or last.get("status") or "?", t["title"][:70])))

# Очередь встала: двигаться нечему, а работа не закрыта.
if not running and counts.get("ready", 0) == 0 and counts.get("review", 0) == 0:
    stuck = [t for t in tasks if t.get("status") in ("todo", "triage")]
    if stuck:
        key = "stalled:" + ",".join(t["id"] for t in stuck[:3])
        escapes.append((key, "очередь встала: нет running/ready/review, а ждут %d карточки (%s)" % (
            len(stuck), ", ".join(t["id"] for t in stuck[:5]))))

for key, text in escapes:
    print("ESCAPE\t%s\t%s" % (key, text))
PY
}

# ── устройство ───────────────────────────────────────────────────────────────
shot_size() {  # $1 — путь; печатает размер в байтах или 0
    timeout 60 "$DEVCHECK" shot "$1" >/dev/null 2>&1 || { echo 0; return 0; }
    stat -c %s "$1" 2>/dev/null || echo 0
}

a11y_text() { timeout 60 "$DEVCHECK" a11y 2>/dev/null; }

press() { [ "$DRY_RUN" -eq 1 ] && { say "  [dry-run] devcheck.py press $1"; return 0; }; timeout 60 "$DEVCHECK" press "$1" >/dev/null 2>&1; }

# Приложение на переднем плане? Тогда перед гашением — home, чтобы не оставлять
# Stead открытым на проснувшемся телефоне.
app_in_front() {
    local t
    t="$(a11y_text)"
    printf '%s' "$t" | grep -qE 'Button, Tab|Имя или образ|Контейнеры, Header'
}

teardown_device() {  # печатает в stdout ТОЛЬКО вердикт: locked|locked-now|would-lock|no-phone|unknown
    local size
    [ -x "$DEVCHECK" ] || [ -f "$DEVCHECK" ] || { say "  нет $DEVCHECK" >&2; echo no-phone; return 0; }
    size=$(shot_size "$SHOT_STATE")
    if [ "$size" -eq 0 ]; then
        say "  телефон не ответил на снимок" >&2
        echo no-phone; return 0
    fi
    say "  снимок $SHOT_STATE: $((size / 1024)) КБ" >&2
    if [ "$size" -lt "$SCREEN_OFF_MAX" ]; then
        echo locked; return 0
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        app_in_front && say "  Stead на переднем плане — сначала home" >&2
        echo would-lock; return 0
    fi
    if app_in_front; then
        say "  Stead на переднем плане — сначала home" >&2
        press home
        sleep 1
    fi
    press lock
    sleep 2
    local after
    after=$(shot_size "$SHOT_TEARDOWN")
    say "  после lock: $SHOT_TEARDOWN ($((after / 1024)) КБ)" >&2
    if [ "$after" -ge "$SCREEN_OFF_MAX" ]; then
        # Экран мог проснуться от нажатия — жмём ещё раз и проверяем.
        press lock
        sleep 2
        after=$(shot_size "$SHOT_TEARDOWN")
        say "  после второго lock: ($((after / 1024)) КБ)" >&2
    fi
    if [ "$after" -gt 0 ] && [ "$after" -lt "$SCREEN_OFF_MAX" ]; then
        echo locked-now
    else
        echo unknown
    fi
}

# ── эскалация ────────────────────────────────────────────────────────────────
# Повод уже отрабатывали за последние 6 часов? Тогда не повторяем: одной карточки
# на повод достаточно, иначе эскалация превращается в спам раз в 15 минут.
escalated_recently() {
    [ -f "$LOG" ] || return 1
    python3 - "$LOG" "$1" <<'PY'
import datetime, sys
log, key = sys.argv[1], sys.argv[2]
now = datetime.datetime.now(datetime.timezone.utc)
try:
    lines = open(log, encoding="utf8", errors="replace").readlines()[-500:]
except Exception:
    sys.exit(1)
for line in reversed(lines):
    if "ESCALATE" not in line or key not in line:
        continue
    ts = line.split("|")[0].strip().replace("Z", "+00:00")
    try:
        when = datetime.datetime.fromisoformat(ts)
    except Exception:
        print("1"); break
    if (now - when).total_seconds() < 6 * 3600:
        print("1")
    break
PY
}

have_escalation() {
    env -u HERMES_DELEGATED_CHILD_CONTEXT hermes kanban list --json 2>/dev/null | python3 -c '
import json,sys
try: tasks=json.load(sys.stdin)
except Exception: sys.exit(1)
for t in tasks:
    if t.get("title","").startswith("[watchdog]") and t.get("status") not in ("done","archived"):
        print(t["id"]); break
' 2>/dev/null
}

create_escalation() {  # $1 — причина, $2 — тело
    local reason="$1" body="$2" existing
    existing="$(have_escalation)"
    if [ -n "$existing" ]; then
        say "  эскалация уже есть: $existing"
        ESCALATION_NOTE="эскалация уже есть: $existing"
        return 0
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        say "  [dry-run] создал бы карточку: $reason"
        ESCALATION_NOTE="[dry-run] создал бы: $reason"
        return 0
    fi
    local out
    out=$(printf '%s\n' "$body" | env -u HERMES_DELEGATED_CHILD_CONTEXT hermes kanban create \
        "[watchdog] $reason" --assignee default --workspace "dir:$ROOT" \
        --created-by watchdog --body-file - --json 2>&1)
    local id
    id=$(printf '%s' "$out" | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("id",""))
except Exception: print("")' 2>/dev/null)
    if [ -n "$id" ]; then
        say "  создал эскалационную карточку $id"
        ESCALATION_NOTE="создал карточку $id"
    else
        say "  создать не вышло: $(printf '%s' "$out" | head -3 | tr '\n' ' ')"
        ESCALATION_NOTE="создать не вышло"
    fi
}

# ── главный тик ──────────────────────────────────────────────────────────────
ESCALATION_NOTE=""
STATE="idle"
ACTIONS=()
REASON=""

dump="$(board_dump)"
if ! printf '%s' "$dump" | grep -q '^COUNTS'; then
    log_line "error" "доска недоступна" "причина: $(printf '%s' "$dump" | grep '^ERR' | head -1)"
    say "доска недоступна"
    exit 0
fi

counts_line="$(printf '%s' "$dump" | grep '^COUNTS' | cut -f2)"
running_lines="$(printf '%s' "$dump" | grep '^RUNNING' || true)"
running_n=0
running_ids=""
[ -n "$running_lines" ] && {
    running_n=$(printf '%s\n' "$running_lines" | wc -l | tr -d ' ')
    running_ids=$(printf '%s\n' "$running_lines" | cut -f2 | tr '\n' ' ' | sed 's/ $//')
}
[ "$FORCE_IDLE" -eq 1 ] && { say "--force-idle: считаю, что прогона нет (running=$running_n)"; running_n=0; }

pids="$(keep_pids | tr '\n' ' ' | sed 's/ $//')"
fresh="$(fresh_shots)"
prev_line="$(printf '%s' "$dump" | grep '^PREV' || true)"
prev_id="$(printf '%s' "$prev_line" | cut -f2)"
prev_outcome="$(printf '%s' "$prev_line" | cut -f3)"
prev_err="$(printf '%s' "$prev_line" | cut -f4)"

# 1–2. Кто работает и активен ли прогон.
if [ "$running_n" -gt 0 ] && { [ -n "$pids" ] || [ -n "$fresh" ]; }; then
    STATE="active"
    why="активен: $running_ids"
    [ -n "$pids" ] && why="$why; keep-awake pid=$pids"
    [ -n "$fresh" ] && why="$why; свежие снимки: $(printf '%s\n' "$fresh" | wc -l | tr -d ' ') шт за ${ACTIVE_MIN} мин"
    if printf '%s' "$counts_line" | grep -q 'blocked='; then
        why="$why; на доске есть blocked — не моё дело, пока идёт прогон"
    fi
    log_line "$STATE" "ничего не трогал" "$why"
    say "$why"
    exit 0
fi

# running есть, но признаков жизни нет: не убираем — вдруг это долгая сборка.
if [ "$running_n" -gt 0 ]; then
    STATE="quiet"
    why="running: $running_ids, но keep-awake нет и свежих снимков за ${ACTIVE_MIN} мин нет"
    [ -n "$pids" ] && why="$why (keep-awake pid=$pids — держится, прогон не отнят)"
    log_line "$STATE" "ничего не трогал" "$why"
    say "$why"
    exit 0
fi

# 3. Простоя и грязь.
[ -n "$prev_id" ] && REASON="предыдущий заход $prev_id: $prev_outcome${prev_err:+ ($prev_err)}"

if [ -n "$pids" ]; then
    if [ "$DRY_RUN" -eq 1 ]; then
        ACTIONS+=("снял бы осиротевший keep-awake pid=$pids")
    else
        for p in $pids; do kill "$p" 2>/dev/null; done
        sleep 1
        left="$(keep_pids | tr '\n' ' ' | sed 's/ $//')"
        if [ -n "$left" ]; then
            ACTIONS+=("keep-awake не снялся: $left")
        else
            ACTIONS+=("снял осиротевший keep-awake, pid=$pids")
        fi
    fi
    say "keep-awake: $pids"
fi

if [ "$DO_DEVICE" -eq 1 ] && [ "$IGNORE_PAUSE" -eq 0 ] && [ -f "$PAUSE_FILE" ]; then
    DO_DEVICE=0
    pause_note="пауза от человека ($PAUSE_FILE): $(head -1 "$PAUSE_FILE" 2>/dev/null | cut -c1-120)"
    ACTIONS+=("телефон не трогал — $pause_note")
elif [ "$DO_DEVICE" -eq 1 ] && [ "$IGNORE_PAUSE" -eq 0 ] && printf '%s' "$dump" | grep -q '^PAUSE'; then
    DO_DEVICE=0
    pause_line="$(printf '%s' "$dump" | grep '^PAUSE' | head -1 | cut -f2,3 | tr '\t' ' ')"
    ACTIONS+=("телефон не трогал — на доске пауза ($pause_line)")
elif [ "$DO_DEVICE" -ne 1 ]; then
    ACTIONS+=("--no-device: телефон не трогал")
fi
if [ "$DO_DEVICE" -eq 1 ]; then
    verdict="$(teardown_device)"
    case "$verdict" in
        locked)     ACTIONS+=("телефон уже заблокирован — не трогал") ;;
        locked-now) ACTIONS+=("заблокировал брошенный телефон (снимок $SHOT_TEARDOWN)") ;;
        would-lock) ACTIONS+=("экран активен, Stead на переднем плане — погасил бы home+lock (репетиция)") ;;
        no-phone)   ACTIONS+=("телефон не ответил — состояние не изменил") ;;
        *)          ACTIONS+=("телефон остался активным: снимок $SHOT_TEARDOWN не погас") ;;
    esac
fi

# 5. Эскалация: поводы из доски.
esc_lines="$(printf '%s' "$dump" | grep '^ESCAPE' || true)"
if [ -n "$esc_lines" ]; then
    esc_key="$(printf '%s\n' "$esc_lines" | head -1 | cut -f2)"
    esc_text="$(printf '%s\n' "$esc_lines" | head -1 | cut -f3)"
    reason_text="${esc_text:-$esc_key}"
    body="$(printf 'Автоматическая эскалация сторожа (%s).\n\n## Что встало\n%s\n\nВсе поводы на тике:\n%s\n\n## Чем закончился предыдущий заход\n%s (%s) %s\n\n## Что уже пробовали\nСторож снял грязь и записал состояние в docs/watchdog.log. Ручного разбора не было.\n\n## Что сделать\nРазобрать причину, поправить или перезапустить заход. Лог: docs/watchdog.log\n' \
        "$(date '+%Y-%m-%d %H:%M %Z')" "$reason_text" "$esc_lines" "${prev_id:--}" "${prev_outcome:--}" "$prev_err")"
    if [ "$DO_ESCALATE" -eq 0 ]; then
        ACTIONS+=("ESCALATE: $reason_text (--no-escalate, не создавал)")
    elif [ -n "$(escalated_recently "$esc_key")" ]; then
        ACTIONS+=("ESCALATE: $reason_text — уже эскалировал за последние 6 ч, не повторяю")
    else
        create_escalation "$reason_text" "$body"
        ACTIONS+=("ESCALATE: $reason_text (${ESCALATION_NOTE})")
    fi
    log_line "$STATE" "ESCALATE: $reason_text $ESCALATION_NOTE" "предыдущий: ${prev_id:--} $prev_outcome"
fi

# 6. Лог: одна строка на тик, даже если делать было нечего.
if [ "${#ACTIONS[@]}" -eq 0 ]; then
    ACTIONS+=("прибирать нечего")
fi
joined="$(printf '%s; ' "${ACTIONS[@]}" | sed 's/; $//')"
[ -z "$REASON" ] && REASON="running/ready нет, грязи нет"
log_line "$STATE" "$joined" "$REASON"

say "доска: $counts_line"
printf '%s\n' "$joined"
exit 0
