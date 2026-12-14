#!/usr/bin/env bash
# Гостевой смоук на Linux: поднимает тот же гость, что уходит в приложение
# (guest.img + vmlinuz + initramfs-virt + data.img), в qemu-system-aarch64
# на `-M virt`, без графики, и ждёт в консоли строку `docker отвечает`.
#
# Телефон не нужен, iOS-сборка не нужна. Прогонять при изменении guest/init
# и перед релизом (см. docs/dev.md).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RES="${GUEST_RESOURCES_DIR:-$ROOT/App/Resources}"
QEMU="${QEMU_SYSTEM_AARCH64:-qemu-system-aarch64}"
TIMEOUT="${GUEST_SMOKE_TIMEOUT:-300}"

die() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

if ! command -v "$QEMU" >/dev/null 2>&1; then
    printf 'FAIL: не найден %s\n' "$QEMU" >&2
    printf 'Установка (Fedora): sudo dnf install qemu-system-aarch64\n' >&2
    printf 'Debian/Ubuntu:      sudo apt install qemu-system-arm\n' >&2
    exit 1
fi

for tool in python3; do
    command -v "$tool" >/dev/null 2>&1 || die "нет утилиты $tool"
done
for f in guest.img.zlib data.img.zlib data.img.map.json vmlinuz initramfs-virt; do
    [ -s "$RES/$f" ] || die "нет гостевого ресурса $RES/$f (собери: ./scripts/prepare-guest.sh)"
done
[ -d "$RES/bios" ] || die "нет $RES/bios (BIOS для QEMU, см. scripts/fetch-engine.sh)"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/guest-smoke.XXXXXX")"
LOG="$TMP/console.log"
PID=""
cleanup() {
    if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
        kill "$PID" 2>/dev/null || true
        wait "$PID" 2>/dev/null || true
    fi
    chmod -R u+w "$TMP" 2>/dev/null || true
    rm -rf "$TMP"
}
trap cleanup EXIT

echo "==> разворачиваю образы в $TMP"
T0=$(date +%s)
python3 "$ROOT/scripts/guest-unpack.py" "$RES" "$TMP" || die "не удалось развернуть образы"
T1=$(date +%s)
echo "    образы готовы за $((T1 - T0)) с"
GUEST_SHA_BEFORE="$(sha256sum "$TMP/guest.img" | cut -d' ' -f1)"

echo "==> запускаю гостя (таймаут ${TIMEOUT} с, лог $LOG)"
"$QEMU" \
    -M virt -cpu max -accel tcg,thread=single -smp 2 -m 1024 \
    -nographic -monitor none \
    -kernel "$RES/vmlinuz" \
    -initrd "$RES/initramfs-virt" \
    -append "console=ttyAMA0 root=/dev/vda rw loglevel=7" \
    -drive "file=$TMP/guest.img,if=virtio,format=raw,cache=writeback,id=root" \
    -drive "file=$TMP/data.img,if=virtio,format=raw,cache=writeback,id=data" \
    -netdev user,id=net0 \
    -device virtio-net-pci,netdev=net0 \
    -L "$RES/bios" \
    >"$LOG" 2>&1 &
PID=$!

DEADLINE=$((T1 + TIMEOUT))
VERSION=""
while now=$(date +%s); [ "$now" -lt "$DEADLINE" ]; do
    if ! kill -0 "$PID" 2>/dev/null; then
        printf 'FAIL: QEMU завершился до готовности docker, последние 20 строк:\n'
        tail -n 20 "$LOG"
        exit 1
    fi
    if grep -q 'docker отвечает' "$LOG"; then
        VERSION="$(grep -m1 'docker отвечает.*этап=ready' "$LOG" \
            | sed -n 's/.*этап=ready (\([^)]*\)).*/\1/p' || true)"
        break
    fi
    sleep 1
done

if [ -z "$VERSION" ] && ! grep -q 'docker отвечает' "$LOG"; then
    printf 'FAIL: docker не ответил за %s с, последние 20 строк:\n' "$TIMEOUT"
    tail -n 20 "$LOG"
    exit 1
fi

T2=$(date +%s)
echo "OK: docker ${VERSION:-?}"
echo "    образы $((T1 - T0)) с, docker ответил за $((T2 - T1)) с, всего $((T2 - T0)) с"

# Неизменяемый корень: гость обязан подтвердить ro и запрет записи в /,
# а guest.img до и после прогона должен совпасть по sha256.
DEADLINE=$(( $(date +%s) + 30 ))
while now=$(date +%s); [ "$now" -lt "$DEADLINE" ]; do
    if grep -q 'корень только для чтения' "$LOG" && grep -q 'запись в корень запрещена' "$LOG"; then
        break
    fi
    sleep 1
done
grep -q 'корень только для чтения' "$LOG" \
    || die "root не переведён в ro: в консоли нет «корень только для чтения»"
grep -q 'запись в корень запрещена' "$LOG" \
    || die "запись в / не запрещена: в консоли нет «запись в корень запрещена»"

kill "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true
PID=""
GUEST_SHA_AFTER="$(sha256sum "$TMP/guest.img" | cut -d' ' -f1)"
[ "$GUEST_SHA_BEFORE" = "$GUEST_SHA_AFTER" ] \
    || die "guest.img изменился за прогон: $GUEST_SHA_BEFORE → $GUEST_SHA_AFTER"
echo "OK: immutable root — / ro, запись в / запрещена, sha256 guest.img не изменился"
