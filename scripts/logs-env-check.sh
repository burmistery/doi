#!/usr/bin/env bash
# Снимок данных среды до и после «Очистить все логи» + сравнение.
#
#   ./logs-env-check.sh before   — снять /containers, /images, /volumes в /tmp/stead-env-before
#   ./logs-env-check.sh after    — снять в /tmp/stead-env-after и сравнить с before
#
# Данные среды живут в гостевой файловой системе; снимок снимается через
# Docker API гостя (devcheck.py api), то есть это правда о демоне, а не о том,
# что приложение думает.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DC="$ROOT/scripts/devcheck.py"
MODE="${1:-before}"
DIR="/tmp/stead-env-$MODE"
# Режим устройства: без allow к телефону нельзя вовсе (scripts/device_gate.py).
python3 "$ROOT/scripts/device_gate.py" require scripts/logs-env-check.sh "$@" || exit $?
mkdir -p "$DIR"

snap() {
  local name="$1" path="$2"
  python3 "$DC" api "$path" > "$DIR/$name.json" 2> "$DIR/$name.err"
  echo "$name: $(wc -c < "$DIR/$name.json") байт"
}

snap containers "/containers/json?all=1"
snap images "/images/json"
snap volumes "/volumes"

# Сводка: id/имена, чтобы сравнение не ломалось на порядке полей и таймстемпах.
python3 - "$DIR" <<'PY'
import json, sys, pathlib
d = pathlib.Path(sys.argv[1])

def load(name):
    try:
        return json.loads((d / f"{name}.json").read_text())
    except Exception:
        return None

summary = {}
c = load("containers")
if isinstance(c, list):
    summary["containers"] = sorted(x.get("Id", "")[:12] for x in c)
i = load("images")
if isinstance(i, list):
    summary["images"] = sorted(x.get("Id", "")[:19] for x in i)
v = load("volumes")
if isinstance(v, dict) and isinstance(v.get("Volumes"), list):
    summary["volumes"] = sorted(x.get("Name", "") for x in v["Volumes"])
(d / "summary.json").write_text(json.dumps(summary, ensure_ascii=False, indent=1))
print(json.dumps(summary, ensure_ascii=False))
PY

if [ "$MODE" = after ] && [ -f /tmp/stead-env-before/summary.json ]; then
  echo "== сравнение =="
  if diff -u /tmp/stead-env-before/summary.json "$DIR/summary.json" > "$DIR/diff.txt"; then
    echo "PASS: контейнеры, образы и тома те же"
  else
    echo "FAIL: данные среды изменились"; cat "$DIR/diff.txt"
  fi
fi
