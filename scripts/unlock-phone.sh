#!/usr/bin/env bash
# Единственный разрешённый способ разблокировать iPhone.
#
# Зачем обёртка, а не «правило в контракте»: правила словами боты нарушают, а
# код — нет. Здесь три вещи, которых нет в голом `devcheck.py unlock`:
#
#   1) один разблокировщик за раз (flock): два воркера, дерущиеся за телефон, —
#      это и есть та гонка, из-за которой попытки сгорают;
#   2) бюджет попыток: не больше двух за 30 минут без --force, потому что при
#      включённом «Стирать данные» десятая попытка стирает телефон;
#   3) сначала dry-run (3 с, ни одного нажатия): если экран уже разблокирован,
#      код не вводится вообще — самая частая ошибка «разблокировал вслепую».
#
# Использование:
#   ./scripts/unlock-phone.sh --dry-run    # что на экране (stdout — состояние) и план
#   ./scripts/unlock-phone.sh --state      # только машинное состояние, без прозы
#   STEAD_PASSCODE=1234 ./scripts/unlock-phone.sh  # разблокировать
#   ./scripts/unlock-phone.sh 1234                 # то же с кодом в аргументе
#   ./scripts/unlock-phone.sh --force 1234         # сбросить бюджет попыток (человек решил)
#
# Машинный контракт (его читает вызывающий код, а не человек):
#   stdout --dry-run / --state: ровно одно слово из
#       unlocked | keypad | passcode | biometric | swipe | off
#   код выхода: 0 — состояние прочитано; 1 — телефон недоступен или не удалось
#       разблокировать (причина в stderr); 2 — отказано обёрткой (занято,
#       бюджет исчерпан, нет кода).
#   Устройство недоступно — это НЕ `off`: `off` значит «экран погашен, дерево
#   снялось». Если телефон не отвечает, stdout пуст, код 1 и причина словами.
#
# Код нигде не сохраняется: ни в файлах, ни в логах (в историю оболочки не
# попадает, если вызывать с STEAD_PASSCODE).
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
DEVCHECK="$ROOT/scripts/devcheck.py"
STATE_DIR="$ROOT/dist"
LOCK_FILE="$STATE_DIR/.unlock.lock"
LOG_FILE="$STATE_DIR/.unlock.attempts"
WINDOW_MINUTES=30
MAX_ATTEMPTS=2
STATES="unlocked keypad passcode biometric swipe off"

force=0
dry=0
state_only=0
rest=()
for arg in "$@"; do
  case "$arg" in
    --force) force=1 ;;
    --dry-run) dry=1 ;;
    --state) state_only=1 ;;
    *) rest+=("$arg") ;;
  esac
done

mkdir -p "$STATE_DIR"

if ! command -v flock >/dev/null 2>&1; then
  echo "unlock-phone: нет команды flock (пакет util-linux) — без неё два воркера могут" >&2
  echo "  нажать код одновременно и сжечь попытки. Установи util-linux." >&2
  exit 2
fi

# 1. Один разблокировщик за раз. Не ждём: чужой прогон может держать замок
#    десятки секунд, а второй вход в это время означает две печати кода.
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  holder=$(pgrep -af 'unlock-phone\.sh|devcheck\.py unlock' 2>/dev/null \
             | grep -v "^$$ " | grep -v pgrep | head -2 | cut -c1-140 | tr '\n' ';')
  echo "unlock-phone: телефон уже разблокирует другой процесс — не вмешиваюсь," >&2
  echo "  чтобы не напечатать код дважды и не сжечь попытку." >&2
  [ -n "$holder" ] && echo "  кто: $holder" >&2
  exit 2
fi

# 2. Сначала состояние: dry-run и --state ничего не нажимают и бюджетом не
#    ограничены. Одно чтение дерева доступности (~3 с), не два.
state_err="$STATE_DIR/.unlock.state.err"
state=$("$DEVCHECK" unlock --state 2>"$state_err")
rc=$?
if [ "$rc" -ne 0 ] || [ -z "$state" ]; then
  echo "unlock-phone: телефон недоступен — не могу прочитать состояние экрана," >&2
  echo "  разблокировка не начата (нажатий не было)." >&2
  sed 's/^/  /' "$state_err" >&2
  rm -f "$state_err"
  exit 1
fi
token=$(printf '%s\n' "$state" | head -1)
case " $STATES " in
  *" $token "*) ;;
  *)
    echo "unlock-phone: devcheck ответил непонятным состоянием «$token» — нажатий не было." >&2
    sed 's/^/  /' "$state_err" >&2
    rm -f "$state_err"
    exit 1
    ;;
esac

case "$token" in
  unlocked) what="экран уже разблокирован — код не вводился" ;;
  keypad) what="клавиатура кода на экране" ;;
  passcode) what="видна подсказка «Введите код», клавиатуры нет — её поднимет devcheck" ;;
  biometric) what="ждёт Face ID или «Использовать код», сам код не введётся" ;;
  swipe) what="локскрин: сначала свайп вверх, затем код" ;;
  off) what="экран погашен — devcheck разбудит телефон" ;;
  *) what="состояние $token" ;;
esac

if [ "$state_only" -eq 0 ]; then
  echo "unlock-phone: $what" >&2
  sed 's/^/  /' "$state_err" >&2
fi
rm -f "$state_err"

if [ "$token" = "unlocked" ]; then
  printf '%s\n' "$token"
  [ "$state_only" -eq 0 ] && echo "уже разблокирован — код не вводился" >&2
  exit 0
fi
if [ "$dry" -eq 1 ] || [ "$state_only" -eq 1 ]; then
  printf '%s\n' "$token"
  exit 0
fi

# 3. Код нужен: без него попытку не тратим.
if [ ${#rest[@]} -eq 0 ] && [ -z "${STEAD_PASSCODE:-}" ]; then
  echo "unlock-phone: нужен код разблокировки — попытка не потрачена." >&2
  echo "  STEAD_PASSCODE=<код> ./scripts/unlock-phone.sh   или   ./scripts/unlock-phone.sh <код>" >&2
  exit 2
fi

# 4. Бюджет попыток в окне. Считаем выполненные попытки (в том числе те, что
#    кончились отказом без нажатий, — ошибиться в сторону «ещё можно» здесь
#    дороже, чем потратить бюджет на лишний отказ).
now=$(date +%s)
touch "$LOG_FILE"
if [ "$force" -eq 0 ]; then
  window=$((WINDOW_MINUTES * 60))
  read -r recent oldest <<<"$(awk -v now="$now" -v win="$window" '
      $1 + 0 > now - win { count++; if (oldest == "" || $1 + 0 < oldest) oldest = $1 + 0 }
      END { print count + 0, oldest + 0 }' "$LOG_FILE")"
  if [ "$recent" -ge "$MAX_ATTEMPTS" ]; then
    wait_min=$(( (window - (now - oldest) + 59) / 60 ))
    [ "$wait_min" -lt 1 ] && wait_min=1
    echo "unlock-phone: за последние ${WINDOW_MINUTES} минут было ${recent} неудачных попыток — код не ввожу." >&2
    echo "  Бюджет ${MAX_ATTEMPTS} попытки за ${WINDOW_MINUTES} минут: при включённом «Стирать данные»" >&2
    echo "  десять промахов стирают телефон." >&2
    echo "  Повторить можно через ~${wait_min} мин. Если человек решил рискнуть —" >&2
    echo "  ./scripts/unlock-phone.sh --force <код>." >&2
    exit 2
  fi
fi

# 5. Одна настоящая попытка. Отметка ставится до нажатий: если процесс убьют
#    посередине, попытка всё равно считается потраченной.
echo "$now" >> "$LOG_FILE"
STEAD_ALLOW_RAW_HID=1 "$DEVCHECK" unlock "${rest[@]}" 2>&1 \
  | sed 's/^/unlock-phone: /' >&2
rc=${PIPESTATUS[0]}
if [ "$rc" -eq 0 ]; then
  # Успех бюджет не тратит: иначе телефон, заблокировавшийся через минуту,
  # не разблокировать 30 минут.
  if [ -s "$LOG_FILE" ]; then
    head -n -1 "$LOG_FILE" >"$LOG_FILE.tmp" && mv "$LOG_FILE.tmp" "$LOG_FILE"
  fi
  printf 'unlocked\n'
  exit 0
fi
echo "unlock-phone: разблокировка не удалась — повторов не делать, карточке нужен человек." >&2
exit 1
