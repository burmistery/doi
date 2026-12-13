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
#   ./scripts/unlock-phone.sh --dry-run          # что на экране, ничего не нажимая
#   STEAD_PASSCODE=1234 ./scripts/unlock-phone.sh  # разблокировать
#   ./scripts/unlock-phone.sh 1234                 # то же с кодом в аргументе
#   ./scripts/unlock-phone.sh --force 1234         # сбросить бюджет попыток (человек решил)
#
# Код нигде не сохраняется: ни в файлах, ни в логах (в историю оболочки не
# попадает, если вызывать с STEAD_PASSCODE). Код возврата 0 — разблокировано,
# 1 — нет (причина в stderr), 2 — отказано обёрткой (занято/бюджет).
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
DEVCHECK="$ROOT/scripts/devcheck.py"
STATE_DIR="$ROOT/dist"
LOCK_FILE="$STATE_DIR/.unlock.lock"
LOG_FILE="$STATE_DIR/.unlock.attempts"
WINDOW_MINUTES=30
MAX_ATTEMPTS=2

force=0
dry=0
rest=()
for arg in "$@"; do
  case "$arg" in
    --force) force=1 ;;
    --dry-run) dry=1 ;;
    *) rest+=("$arg") ;;
  esac
done

mkdir -p "$STATE_DIR"

# 1. Один разблокировщик за раз.
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  echo "unlock-phone: телефон уже разблокирует другой процесс — не вмешиваюсь" >&2
  echo "  (кто: $(pgrep -af 'unlock-phone|devcheck.py unlock' | grep -v pgrep | head -2 | cut -c1-120))" >&2
  exit 2
fi

# 2. Сначала состояние: dry-run ничего не нажимает и бюджетом не ограничен.
# 2. Сначала состояние: если уже разблокирован — не нажимаем ничего.
state_line=$("$DEVCHECK" unlock --dry-run 2>&1 | head -1)
echo "unlock-phone: $state_line" >&2
case "$state_line" in
  *"state=unlocked"*)
    echo "уже разблокирован — код не вводился"
    exit 0 ;;
esac
if [ "$dry" -eq 1 ]; then
  exit 0
fi

# 3. Бюджет попыток в окне.
now=$(date +%s)
touch "$LOG_FILE"
if [ "$force" -eq 0 ]; then
  recent=$(awk -v now="$now" -v win=$((WINDOW_MINUTES * 60)) '$1 > now - win' "$LOG_FILE" | wc -l)
  if [ "$recent" -ge "$MAX_ATTEMPTS" ]; then
    echo "unlock-phone: за последние ${WINDOW_MINUTES} мин было ${recent} попытки — не ввожу код." >&2
    echo "  При «Стирать данные» десять промахов стирают телефон. Нужен человек:" >&2
    echo "  или подождите, или ./scripts/unlock-phone.sh --force <код> после его решения." >&2
    exit 2
  fi
fi

# 4. Одна настоящая попытка.
echo "$now" >> "$LOG_FILE"
STEAD_ALLOW_RAW_HID=1 "$DEVCHECK" unlock "${rest[@]}" 2>&1 | sed 's/^/unlock-phone: /' >&2
rc=${PIPESTATUS[0]}
if [ "$rc" -eq 0 ]; then
  echo "разблокировано"
  exit 0
fi
echo "unlock-phone: разблокировка не удалась — карточку в blocked/capability, повторов не делать" >&2
exit 1
