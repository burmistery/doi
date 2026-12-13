#!/usr/bin/env bash
# Обёртка общего бинаря pymobiledevice3: перед ним стоит один гейт — device_gate.py.
#
# Сама обёртка ничего не решает и режим не читает: файл ~/.hermes/stead-device-mode
# разбирает scripts/device_gate.py, и он же пишет журнал отказов. Ставится
# scripts/install-device-gate.sh в ~/.local/pymd3/bin/pymobiledevice3; в репозитории
# копия нужна, чтобы установка была воспроизводимой, а не «кто-то поправил бинарь».
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REAL="$HERE/pymobiledevice3.lib"
[ -x "$REAL" ] || [ -f "$REAL" ] || {
    echo "обёртка: рядом нет pymobiledevice3.lib ($REAL)" >&2
    exit 1
}

# Гейт: установленная копия (её кладёт install-device-gate.sh), иначе репозиторий.
GATE="${STEAD_DEVICE_GATE:-$HOME/.local/lib/stead/device_gate.py}"
if [ ! -f "$GATE" ]; then
    GATE="$HOME/Projects/Stead/scripts/device_gate.py"
fi
if [ ! -f "$GATE" ]; then
    echo "обёртка: нет гейта ($GATE). Поставь: ./scripts/install-device-gate.sh" >&2
    exit 2
fi

PY="$HOME/.local/pymd3/bin/python"
[ -x "$PY" ] || PY="python3"
exec "$PY" "$GATE" shim "$REAL" "$@"
