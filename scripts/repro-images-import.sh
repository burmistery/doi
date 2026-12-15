#!/usr/bin/env bash
# Репро «этап=images» с реальным OCI-раскладом (code-server) в Linux-госте:
# ro virtio-blk ISO 9660+Joliet -> mount -> bind-mount блобов в content store ->
# `ctr -n moby images import --no-unpack` (как guest/init/stead-images-import).
#
# Гость (guest/init/stead-images-import в диагностической ветке) раз в 30 с
# печатает в консоль срез состояния с маркерами DIAG===BEGIN..DIAG===END:
# ps -ef, wchan/stack/fd для ctr и containerd, ls -la blobs/sha256,
# ctr -n moby images ls, dmesg | tail -30.
#
# Использование:
#   scripts/repro-images-import.sh <oci-layout-dir> [<iso>]
# Переменные:
#   GUEST_SMOKE_ISO=<iso>       — готовый ISO (иначе соберётся из расклада)
#   GUEST_RESOURCES_DIR=<dir>   — гостевые артефакты (по умолчанию App/Resources)
#   REPRO_TIMEOUT=<сек>         — сколько ждать готовности образов (по умолчанию 420)
#   REPRO_LOG=<файл>            — куда сохранить консоль гостя
#   QEMU_SYSTEM_AARCH64 / QEMU_RPM_ROOT — как в scripts/iso-virtio-blk-smoke.sh
#
# Код возврата: 0 — гонка завершилась (ctr import завершился, «образы: готово»);
#               2 — воспроизведено зависание (за REPRO_TIMEOUT нет «образы: готово»);
#               1 — ошибка запуска/гость умер раньше.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OCI="${1:-${GUEST_SMOKE_INDEX:-}}"
ISO="${GUEST_SMOKE_ISO:-${2:-}}"
TIMEOUT="${REPRO_TIMEOUT:-420}"
RES="${GUEST_RESOURCES_DIR:-$ROOT/App/Resources}"

die() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

[ -n "$OCI" ] || die "usage: $0 <oci-layout-dir> [<iso>]"
[ -f "$OCI/index.json" ] || die "в $OCI нет index.json"

QEMU="${QEMU_SYSTEM_AARCH64:-qemu-system-aarch64}"
if ! command -v "$QEMU" >/dev/null 2>&1; then
    QR="${QEMU_RPM_ROOT:-$HOME/.hermes/profiles/dev3/cache/scratch/qemu-rpm/root}"
    if [ -x "$QR/usr/bin/qemu-system-aarch64" ]; then
        QEMU="$QR/usr/bin/qemu-system-aarch64"
        export LD_LIBRARY_PATH="$QR/usr/lib64:$QR/usr/lib64/qemu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    else
        die "не найден qemu-system-aarch64 (QEMU_SYSTEM_AARCH64/QEMU_RPM_ROOT)"
    fi
fi
for f in guest.img.zlib data.img.zlib data.img.map.json vmlinuz initramfs-virt; do
    [ -s "$RES/$f" ] || die "нет гостевого ресурса $RES/$f (собери: ./scripts/prepare-guest.sh)"
done
BIOS="${GUEST_SMOKE_BIOS:-$RES/bios}"
if [ ! -d "$BIOS" ] && [ -d "$HOME/.cache/stead/engine/bios" ]; then
    BIOS="$HOME/.cache/stead/engine/bios"
fi
[ -d "$BIOS" ] || die "нет BIOS для QEMU ($BIOS)"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/repro-images.XXXXXX")"
LOG="$TMP/console.log"
PID=""
cleanup() {
    if [ -n "${REPRO_LOG:-}" ] && [ -f "$LOG" ]; then
        cp "$LOG" "$REPRO_LOG" 2>/dev/null || true
    fi
    if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
        kill "$PID" 2>/dev/null || true
        wait "$PID" 2>/dev/null || true
    fi
    chmod -R u+w "$TMP" 2>/dev/null || true
    rm -rf "$TMP"
}
trap cleanup EXIT

if [ -z "$ISO" ]; then
    ISO="$TMP/oci.iso"
    echo "==> собираю ISO из $OCI"
    python3 "$ROOT/scripts/make-oci-iso.py" "$OCI" "$ISO" >/dev/null
    echo "    ISO: $ISO ($(stat -c %s "$ISO") Б)"
fi
[ -f "$ISO" ] || die "нет файла ISO: $ISO"
echo "==> ISO: $ISO ($(stat -c %s "$ISO") Б)"

python3 "$ROOT/scripts/guest-unpack.py" "$RES" "$TMP" >/dev/null \
    || die "не удалось развернуть гостевые образы"

echo "==> запускаю гостя (таймаут ${TIMEOUT} с)"
"$QEMU" \
    -M virt -cpu max -accel tcg,thread=single -smp 2 -m 1024 \
    -nographic -monitor none \
    -kernel "$RES/vmlinuz" \
    -initrd "$RES/initramfs-virt" \
    -append "console=ttyAMA0 root=/dev/vda rw loglevel=7" \
    -drive "file=$TMP/guest.img,if=virtio,format=raw,cache=writeback,id=root" \
    -drive "file=$TMP/data.img,if=virtio,format=raw,cache=writeback,id=data" \
    -drive "file=$ISO,if=virtio,format=raw,readonly=on,id=images" \
    -netdev "user,id=net0" \
    -device virtio-net-pci,netdev=net0 \
    -L "$BIOS" >"$LOG" 2>&1 &
PID=$!

STARTED=$(date +%s)
IMAGES_AT=""
DONE=""
while now=$(date +%s); [ "$now" -lt $((STARTED + TIMEOUT)) ]; do
    if ! kill -0 "$PID" 2>/dev/null; then
        printf 'FAIL: QEMU завершился до готовности, последние 20 строк:\n'
        tail -n 20 "$LOG"
        exit 1
    fi
    if [ -z "$IMAGES_AT" ] && grep -aq 'этап=images' "$LOG"; then
        IMAGES_AT=$(( $(date +%s) - STARTED ))
        echo "    этап=images начался на ${IMAGES_AT} с"
    fi
    if grep -aq 'образы: готово' "$LOG"; then
        DONE=$(( $(date +%s) - STARTED ))
        break
    fi
    sleep 1
done

if [ -n "$DONE" ]; then
    echo "OK: зависание не воспроизведено — «образы: готово» через ${DONE} с"
    grep -a '^stead: образы:' "$LOG" | tr -d '\r' | sed 's/^stead: /    /'
    [ -n "${REPRO_LOG:-}" ] && echo "    полный лог гостя: $REPRO_LOG"
    exit 0
fi

if [ -n "$IMAGES_AT" ]; then
    echo "ВОСПРОИЗВЕДЕНО: за ${TIMEOUT} с «образы: готово» не появилось (этап=images на ${IMAGES_AT} с)"
    echo "--- последние 220 строк консоли (последний срез DIAG) ---"
    tail -n 220 "$LOG" | tr -d '\r' | sed 's/^stead: //'
    exit 2
fi

printf 'FAIL: гость не дошёл до этапа images за %s с, последние 40 строк:\n' "$TIMEOUT"
tail -n 40 "$LOG"
exit 1
