#!/usr/bin/env bash
# Ставит гейт к устройству в двух местах, где он обязан быть:
#   ~/.local/lib/stead/device_gate.py          — одна реализация режима (копия scripts/device_gate.py);
#   ~/.local/pymd3/bin/pymobiledevice3         — обёртка scripts/pymobiledevice3-shim.sh
#                                               вместо прежнего гейта, который требовал STEAD_DEVICE_OK.
#
# Зачем копировать, а не ссылаться: бинарь в ~/.local/pymd3 общий для всех деревьев,
# а репозиторий живёт в ветках. Копия обновляется этой командой и сверяется ею же:
#   ./scripts/install-device-gate.sh          — поставить/обновить;
#   ./scripts/install-device-gate.sh --check  — только сверить, ничего не менять.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB_DIR="${STEAD_GATE_LIB_DIR:-$HOME/.local/lib/stead}"
PMD3_BIN="${STEAD_PMD3_BIN:-$HOME/.local/pymd3/bin/pymobiledevice3}"
CHECK=0
[ "${1:-}" = "--check" ] && CHECK=1

drift=0
same() {
    local src=$1 dst=$2
    if [ -f "$dst" ] && cmp -s "$src" "$dst"; then
        return 0
    fi
    return 1
}

if [ "$CHECK" -eq 1 ]; then
    same "$ROOT/scripts/device_gate.py" "$LIB_DIR/device_gate.py" \
        || { echo "расходится: $LIB_DIR/device_gate.py ≠ scripts/device_gate.py"; drift=1; }
    same "$ROOT/scripts/pymobiledevice3-shim.sh" "$PMD3_BIN" \
        || { echo "расходится: $PMD3_BIN ≠ scripts/pymobiledevice3-shim.sh"; drift=1; }
    [ "$drift" -eq 0 ] && echo "гейт устройства установлен и совпадает с репозиторием"
    exit "$drift"
fi

mkdir -p "$LIB_DIR" "$(dirname "$PMD3_BIN")"
install -m 0644 "$ROOT/scripts/device_gate.py" "$LIB_DIR/device_gate.py"
install -m 0755 "$ROOT/scripts/pymobiledevice3-shim.sh" "$PMD3_BIN"
echo "гейт: $LIB_DIR/device_gate.py"
echo "обёртка: $PMD3_BIN"
python3 "$LIB_DIR/device_gate.py" status
