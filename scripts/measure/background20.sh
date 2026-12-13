#!/bin/bash
# 20 минут в фоне: жив ли процесс, что на экране при возврате, целы ли данные, был ли краш.
# Печатает строки «время | событие» в stdout (и в файл, если задан $1).
# Режим устройства: без allow к телефону нельзя вовсе (scripts/device_gate.py).
python3 "$(dirname "$0")/../device_gate.py" require scripts/measure/background20.sh "$@" || exit $?
cd /home/burmistery/Projects/Stead || exit 1
LOG=${1:-/tmp/bgtest.log}
exec > >(tee -a "$LOG") 2>&1
PMD=$HOME/.local/pymd3/bin

echo "старт теста: $(date +%H:%M:%S)"
./scripts/devcheck.py shot /tmp/bg_00_foreground.png >/dev/null 2>&1

echo "$(date +%H:%M:%S) | уход в фон (press home)"
./scripts/devcheck.py press home >/dev/null 2>&1
sleep 5

echo "$(date +%H:%M:%S) | pid в фоне: $(./scripts/devcheck.py pid 2>/dev/null | tail -1)"
for i in $(seq 1 20); do
  sleep 60
  echo "$(date +%H:%M:%S) | минута $i, pid=$(./scripts/devcheck.py pid 2>/dev/null | tail -1)"
done

echo "$(date +%H:%M:%S) | возврат: launch"
T0=$(date +%s.%N)
./scripts/devcheck.py launch >/dev/null 2>&1
for i in $(seq 1 30); do
  if ./scripts/devcheck.py a11y 2>/dev/null | grep -q 'Контейнеры'; then
    T1=$(date +%s.%N)
    echo "$(date +%H:%M:%S) | интерфейс снова в дереве доступности через $(python3 -c "print(round($T1-$T0,1))") с"
    break
  fi
  sleep 1
done
sleep 3
echo "$(date +%H:%M:%S) | pid после возврата: $(./scripts/devcheck.py pid 2>/dev/null | tail -1)"
./scripts/devcheck.py shot /tmp/bg_20min_after.png >/dev/null 2>&1
echo "--- состояние демона после возврата ---"
./scripts/devcheck.py api '/containers/json?all=1' 2>/dev/null | python3 -c "import sys,json;d=json.load(sys.stdin);print([(c['Names'],c['State'],c['Status']) for c in d])" 2>&1 | tail -2
echo "--- память ---"
PID=$(./scripts/devcheck.py pid 2>/dev/null | tail -1 | tr -d ' ')
timeout 120 $PMD/pymobiledevice3 --no-color developer dvt sysmon process single --filter pid=$PID 2>/dev/null \
  | python3 -c "import sys,json;d=json.load(sys.stdin)[0];print({k:d[k] for k in ('pid','physFootprint','memResidentSize','memAnon','procAge','cpuUsageLifetime') if k in d})" 2>&1 | tail -2
echo "итог: $(date +%H:%M:%S)"
