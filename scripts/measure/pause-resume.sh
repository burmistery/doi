#!/usr/bin/env bash
# Прогон «пауза ↔ снятие с паузы» без перезапуска движка.
# Внутри нет модели: только действия и замеры, разбор — потом.
#   ./dist/meas/pause-resume.sh dist/meas/<out>
# ПИН для разблокировки берётся из окружения (STEAD_PIN) и в файлы не пишется.
set -uo pipefail
cd "$(dirname "$0")/../.."
# Режим устройства: без allow к телефону нельзя вовсе (scripts/device_gate.py).
python3 ./scripts/device_gate.py require scripts/measure/pause-resume.sh "$@" || exit $?
OUT=${1:?out dir}; mkdir -p "$OUT"
PMD3=${PMD3:-$HOME/.local/pymd3/bin/pymobiledevice3}
B=${STEAD_BUNDLE:-XTL-GNWR3RGYB2.dev.stead.app}
DC=./scripts/devcheck.py
stamp() { date +%H:%M:%S.%3N; }
pull() { "$PMD3" apps pull "$B" "Library/Application Support/Guest/qemu.log" "$OUT/qemu-$1.log" >/dev/null 2>&1; }
pid() { "$PMD3" developer dvt process-id-for-bundle-id "$B" 2>/dev/null | tail -1; }
dockerid() { $DC api /info 2>/dev/null | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d.get("ID"),d.get("ServerVersion"),d.get("Containers"))' 2>/dev/null; }

echo "== стартовое состояние $(stamp)" | tee "$OUT/run.txt"
$DC doctor 2>&1 | tail -4 | tee -a "$OUT/run.txt"
P0=$(pid); echo "pid до $P0" | tee -a "$OUT/run.txt"
$DC api /version 2>&1 | head -2 | tee -a "$OUT/run.txt"
echo "docker $P0: $(dockerid)" | tee -a "$OUT/run.txt"
pull start

echo "== сценарий А: фон 5 с, три раза" | tee -a "$OUT/run.txt"
for i in 1 2 3; do
  echo "A$i: home $(stamp)" | tee -a "$OUT/run.txt"
  $DC press home >/dev/null 2>&1
  sleep 5
  echo "A$i: launch $(stamp)" | tee -a "$OUT/run.txt"
  "$PMD3" developer dvt launch --no-kill-existing "$B" >/dev/null 2>&1
  echo "A$i: launch вернулся $(stamp)" | tee -a "$OUT/run.txt"
  $DC shot "$OUT/A$i-1.png" >/dev/null 2>&1
  $DC a11y > "$OUT/a11y-A$i.txt" 2>&1
  echo "A$i: снято $(stamp) pid $(pid)" | tee -a "$OUT/run.txt"
  pull "A$i"
  sleep 2
done

echo "== сценарий Б: блокировка экрана 15 с, три раза" | tee -a "$OUT/run.txt"
for i in 1 2 3; do
  echo "Б$i: lock $(stamp)" | tee -a "$OUT/run.txt"
  $DC press lock >/dev/null 2>&1
  sleep 15
  $DC unlock "${STEAD_PIN:?нужен STEAD_PIN в окружении}" > "$OUT/unlock-Б$i.txt" 2>&1
  echo "Б$i: разблокировано $(stamp)" | tee -a "$OUT/run.txt"
  "$PMD3" developer dvt launch --no-kill-existing "$B" >/dev/null 2>&1
  $DC shot "$OUT/B$i-1.png" >/dev/null 2>&1
  $DC a11y > "$OUT/a11y-B$i.txt" 2>&1
  echo "Б$i: снято $(stamp) pid $(pid)" | tee -a "$OUT/run.txt"
  pull "B$i"
  sleep 2
done

echo "== итог" | tee -a "$OUT/run.txt"
echo "pid после $P0: $(pid)" | tee -a "$OUT/run.txt"
echo "docker: $(dockerid)" | tee -a "$OUT/run.txt"
$DC api /version 2>&1 | head -2 | tee -a "$OUT/run.txt"
pull end
