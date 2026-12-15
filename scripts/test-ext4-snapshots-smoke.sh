#!/usr/bin/env bash
# E2E главной гипотезы: цепочка снапшотов containerd, подготовленная в госте
# (`stead-snapshots`), наполняется с iPhone-стороны (`stead-ext4apply` пишет
# OCI-слои в vdb по карте), после чего containerd НЕ распаковывает слои заново
# и контейнер запускается.
#
# Стенд тот же, что у scripts/guest-smoke.sh: guest.img + vmlinuz +
# initramfs-virt + data.img из App/Resources, headless qemu-system-aarch64.
# Сценарий:
#   boot 1 (обычный OCI ISO): docker готов, образ импортирован, `stead-snapshots`,
#     `stead-freeze freeze` (демоны стоп, bind-mount'ы блобов сняты, vdb
#     отмонтирован) → QMP stop (VCPU на паузе, диск чист).
#   Хост: e2fsck -fn data.img, достаём карту debugfs, `stead-ext4apply`
#     дозаписывает 3 слоя в snapshots/<id>/fs, `--verify`, e2fsck -fn, снимаем
#     inode/mtime/ctime/size файлов снапшотов.
#   boot 1 продолжение: QMP cont, `stead-freeze thaw` (e2fsck/mount/prepare
#     блобов/containerd/dockerd) → запускаем контейнер через Docker API,
#     проверяем whiteout и файлы всех трёх слоёв → freeze, QMP quit, e2fsck,
#     сверяем статистику файлов (не переписаны) и карту.
#   boot 2 (холодный старт на том же data.img, ISO с ИСПОРЧЕННЫМ блобом верхнего
#     слоя): openrc сам делает e2fsck/mount/prepare/containerd/dockerd; импорт
#     пропускается по метке; контейнер обязан запуститься и вывести строку, хотя
#     блоб слоя невалиден — значит containerd слой не применял. Снова freeze,
#     quit, e2fsck, сверка статистики.
#
# Требования: qemu-system-aarch64 (или QEMU_SYSTEM_AARCH64 / QEMU_RPM_ROOT),
# e2fsck/debugfs/mke2fs, python3, собранный .build/debug/stead-ext4apply
# (или STEAD_EXT4APPLY=/путь).
#
# Переменные: E2E_BOOT_TIMEOUT (900), E2E_THAW_TIMEOUT (1200),
#   E2E_ARTIFACTS_DIR (сохранить логи/карту/статистику), GUEST_SMOKE_LOG_COPY
#   (скопировать консольные логи сюда), GUEST_SMOKE_TIMEOUT (алиас boot timeout).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RES="${GUEST_RESOURCES_DIR:-$ROOT/App/Resources}"
CANON_REF="docker.io/library/stead-ext4-test:latest"
CHECK_CMD='test ! -e /app/old.txt && test "$(cat /app/keep.txt)" = keep-middle && test "$(cat /app/mid.txt)" = mid-layer && test "$(cat /app/new.txt)" = new-top && test "$(cat /etc/stead-top.txt)" = top-layer && echo ext4-snapshots-ok'
BOOT_TIMEOUT="${GUEST_SMOKE_TIMEOUT:-${E2E_BOOT_TIMEOUT:-900}}"
THAW_TIMEOUT="${E2E_THAW_TIMEOUT:-1200}"
RUN_TIMEOUT="${E2E_RUN_TIMEOUT:-600}"
STEAD_EXT4APPLY="${STEAD_EXT4APPLY:-$ROOT/.build/debug/stead-ext4apply}"
ROOTFS_TAR="${STEAD_ROOTFS_TAR:-$HOME/.cache/stead/guest/rootfs.tar.zst}"

die() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
note() { printf '    %s\n' "$*"; }

# QEMU: из PATH, либо из развёрнутого rpm-корня (см. iso-virtio-blk-smoke.sh).
if [ -n "${QEMU_SYSTEM_AARCH64:-}" ]; then
    QEMU="$QEMU_SYSTEM_AARCH64"
elif command -v qemu-system-aarch64 >/dev/null 2>&1; then
    QEMU="qemu-system-aarch64"
else
    QEMU=""
    for QR in "${QEMU_RPM_ROOT:-}" \
              "$HOME/.hermes/profiles/dev/cache/scratch/qemu-extract/usr" \
              "$HOME/.hermes/profiles/dev3/cache/scratch/qemu-rpm/root"; do
        [ -n "$QR" ] || continue
        if [ -x "$QR/usr/bin/qemu-system-aarch64" ]; then
            QEMU="$QR/usr/bin/qemu-system-aarch64"
            export LD_LIBRARY_PATH="$QR/usr/lib64:$QR/usr/lib64/qemu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
            break
        fi
    done
    [ -n "$QEMU" ] || die "не найден qemu-system-aarch64 (PATH или QEMU_RPM_ROOT)"
fi
[ -x "$QEMU" ] || command -v "$QEMU" >/dev/null 2>&1 || die "нет $QEMU"

for tool in python3 e2fsck debugfs tar; do
    command -v "$tool" >/dev/null 2>&1 || die "нет утилиты $tool"
done
[ -x "$STEAD_EXT4APPLY" ] || die "нет $STEAD_EXT4APPLY (собери: swift build --product stead-ext4apply)"
[ -s "$ROOTFS_TAR" ] || die "нет $ROOTFS_TAR (собери гостя: ./scripts/prepare-guest.sh)"
for f in guest.img.zlib data.img.zlib data.img.map.json vmlinuz initramfs-virt; do
    [ -s "$RES/$f" ] || die "нет ресурса $RES/$f (собери: ./scripts/prepare-guest.sh)"
done
BIOS="${GUEST_SMOKE_BIOS:-$RES/bios}"
if [ ! -d "$BIOS" ] && [ -d "$HOME/.cache/stead/engine/bios" ]; then
    BIOS="$HOME/.cache/stead/engine/bios"
fi
[ -d "$BIOS" ] || die "нет $BIOS (BIOS для QEMU)"

alloc_port() {
    python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'
}

TMP="$(mktemp -d "${TMPDIR:-/tmp}/ext4-snapshots-e2e.XXXXXX")"
LOG1="$TMP/console-1.log"
LOG2="$TMP/console-2.log"
LOG="$LOG1"
PID=""
PID2=""
CHILD_PID=""

cleanup() {
    local rc=$?
    set +e
    for pid in "${PID:-}" "${PID2:-}" "${CHILD_PID:-}"; do
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
        fi
    done
    if [ -n "${E2E_ARTIFACTS_DIR:-}" ]; then
        mkdir -p "$E2E_ARTIFACTS_DIR"
        for f in "$LOG1" "$LOG2" "$TMP/map" "$TMP/ext4apply.log" "$TMP/oci-info.txt" \
                 "$TMP/stats-before.txt" "$TMP/stats-after-run1.txt" \
                 "$TMP/stats-after-run2.txt" "$TMP/stats-run1.diff" "$TMP/stats-run2.diff" \
                 "$TMP/containerd-boot1-before-freeze.log" \
                 "$TMP/containerd-boot1-after-thaw.log" \
                 "$TMP/containerd-boot1-after-run.log" \
                 "$TMP/containerd-boot1-new-run.log" \
                 "$TMP/containerd-boot2-before-run.log" \
                 "$TMP/containerd-boot2-after-run.log" \
                 "$TMP/containerd-boot2-new-run.log" \
                 "$TMP/run1.log" "$TMP/run2.log" "$TMP/e2fsck-before-apply.log" \
                 "$TMP/e2fsck-after-apply.log" "$TMP/e2fsck-after-run1.log" \
                 "$TMP/e2fsck-after-run2.log"; do
            [ -f "$f" ] && cp "$f" "$E2E_ARTIFACTS_DIR/" 2>/dev/null
        done
    fi
    if [ -n "${GUEST_SMOKE_LOG_COPY:-}" ]; then
        {
            [ -f "$LOG1" ] && { echo "=== console boot 1 ==="; cat "$LOG1"; }
            [ -f "$LOG2" ] && { echo "=== console boot 2 ==="; cat "$LOG2"; }
        } > "$GUEST_SMOKE_LOG_COPY" 2>/dev/null || true
    fi
    [ -d "$TMP" ] && chmod -R u+w "$TMP" 2>/dev/null
    [ -d "$TMP" ] && rm -rf "$TMP"
    exit "$rc"
}
trap cleanup EXIT

wait_log() { # pattern timeout log
    local pat="$1" timeout="$2" log="${3:-$LOG}"
    local deadline=$(( $(date +%s) + timeout ))
    while now=$(date +%s); [ "$now" -lt "$deadline" ]; do
        if ! kill -0 "$PID" 2>/dev/null; then
            printf 'FAIL: QEMU завершился, хвост %s:\n' "$log" >&2
            tail -n 40 "$log" >&2 || true
            return 1
        fi
        grep -q -- "$pat" "$log" && return 0
        sleep 1
    done
    printf 'FAIL: таймаут %s с ожидания «%s» в %s, хвост:\n' "$timeout" "$pat" "$log" >&2
    tail -n 50 "$log" >&2 || true
    return 1
}

wait_log_from() { # offset pattern timeout log
    local offset="$1" pat="$2" timeout="$3" log="${4:-$LOG}"
    local deadline=$(( $(date +%s) + timeout ))
    while now=$(date +%s); [ "$now" -lt "$deadline" ]; do
        if ! kill -0 "$PID" 2>/dev/null; then
            printf 'FAIL: QEMU завершился, хвост %s:\n' "$log" >&2
            tail -n 40 "$log" >&2 || true
            return 1
        fi
        if tail -c +$((offset + 1)) "$log" | grep -q -- "$pat"; then
            return 0
        fi
        sleep 1
    done
    printf 'FAIL: таймаут %s с ожидания «%s» после смещения %s в %s, хвост:\n' \
        "$timeout" "$pat" "$offset" "$log" >&2
    tail -n 50 "$log" >&2 || true
    return 1
}

ctl() { # command timeout
    python3 "$ROOT/scripts/guest-control.py" "$CONTROL_PORT" "$1" "${2:-600}"
}

ctl_ok() { # command timeout
    local out
    out="$(ctl "$1" "${2:-600}")" || die "нет ответа канала управления на «$1»"
    [ "$out" = "ok" ] || die "команда «$1» вернула: $out"
    note "control $1 -> ok"
}

ctl_log() { # name outfile
    python3 "$ROOT/scripts/guest-control.py" "$CONTROL_PORT" "log $1" 600 > "$2" \
        || die "не удалось получить лог $1"
    [ -s "$2" ] || die "лог $1 пуст"
    if head -c 8 "$2" | grep -q '^err'; then
        die "лог $1: $(cat "$2")"
    fi
}

start_guest() { # log iso docker_port control_port qmp_port
    local log="$1" iso="$2" dp="$3" cp="$4" qp="$5"
    local netdev="user,id=net0,hostfwd=tcp:127.0.0.1:$dp-:2375,hostfwd=tcp:127.0.0.1:$cp-:2376"
    "$QEMU" \
        -M virt -cpu max -accel tcg,thread=single -smp 2 -m 1024 \
        -nographic -monitor none \
        -kernel "$RES/vmlinuz" \
        -initrd "$RES/initramfs-virt" \
        -append "console=ttyAMA0 root=/dev/vda rw loglevel=7" \
        -drive "file=$TMP/guest/guest.img,if=virtio,format=raw,cache=writeback,id=root" \
        -drive "file=$TMP/guest/data.img,if=virtio,format=raw,cache=writeback,id=data" \
        -netdev "$netdev" \
        -device virtio-net-pci,netdev=net0 \
        -drive "file=$iso,if=virtio,format=raw,readonly=on,id=images" \
        -qmp "tcp:127.0.0.1:$qp,server=on,wait=off" \
        -L "$BIOS" >"$log" 2>&1 &
    if [ "${6:-}" = "second" ]; then
        PID=$!
        PID2=$PID
    else
        PID=$!
        PID2=""
    fi
    LOG="$log"
}

wait_control() { # timeout
    local deadline=$(( $(date +%s) + $1 ))
    local out
    while now=$(date +%s); [ "$now" -lt "$deadline" ]; do
        out="$(python3 "$ROOT/scripts/guest-control.py" "$CONTROL_PORT" status 5 2>/dev/null || true)"
        case "$out" in
            ready*|not-ready*|err*) return 0 ;;
        esac
        sleep 2
    done
    return 1
}

qmp() {
    python3 "$ROOT/scripts/guest-smoke-qmp.py" "$QMP_PORT" "$@"
}

snapshot_stats() { # outfile
    local out="$1" fspath li files f count
    : > "$out"
    while IFS=$'\t' read -r fspath li; do
        fspath="${fspath#/}"
        case "$li" in
            0) files="bin/busybox bin/sh lib/ld-musl-aarch64.so.1 app/keep.txt app/old.txt" ;;
            1) files="app/keep.txt app/mid.txt" ;;
            2) files="app/old.txt app/new.txt etc/stead-top.txt" ;;
            *) continue ;;
        esac
        for f in $files; do
            printf '== layer %s %s ==\n' "$li" "$f" >> "$out"
            debugfs -R "stat /$fspath/$f" "$DATA_IMG" 2>/dev/null \
                | grep -E 'Inode:|Type:|Mode:|Size:|Links:| ctime:| mtime:' >> "$out" || true
        done
    done < <(awk -F '\t' -v ref="$CANON_REF" '!/^#/ && NF == 7 && $7 == ref {print $3 "\t" $5}' "$TMP/map")
    count="$(grep -c '^== layer' "$out" || true)"
    [ "$count" -eq 10 ] || die "в статистике снапшотов $count записей вместо 10"
    count="$(grep -c 'Inode:' "$out" || true)"
    [ "$count" -eq 10 ] || die "в статистике снапшотов $count inode вместо 10 (файлы не записались?)"
}

echo "==> разворачиваю гостя в $TMP"
python3 "$ROOT/scripts/guest-unpack.py" "$RES" "$TMP/guest" || die "не удалось развернуть образы"
GUEST_IMG="$TMP/guest/guest.img"
DATA_IMG="$TMP/guest/data.img"

echo "==> собираю тестовый OCI-образ (3 слоя, whiteout в верхнем) и ISO"
python3 "$ROOT/scripts/make-ext4-test-oci.py" build "$ROOTFS_TAR" "$TMP/oci" \
    | tee "$TMP/oci-info.txt"
cp -a "$TMP/oci" "$TMP/oci-broken"
python3 "$ROOT/scripts/make-ext4-test-oci.py" break-top-layer "$TMP/oci-broken"
python3 "$ROOT/scripts/make-oci-iso.py" "$TMP/oci" "$TMP/images.iso"
python3 "$ROOT/scripts/make-oci-iso.py" "$TMP/oci-broken" "$TMP/images-broken.iso"

DOCKER_PORT="$(alloc_port)"
CONTROL_PORT="$(alloc_port)"
QMP_PORT="$(alloc_port)"

echo "==> boot 1: обычный OCI ISO, ждём docker и импорт образов"
start_guest "$LOG1" "$TMP/images.iso" "$DOCKER_PORT" "$CONTROL_PORT" "$QMP_PORT"
wait_log 'docker отвечает' "$BOOT_TIMEOUT" || die "docker не поднялся"
wait_log 'образы: готово' 300 || die "образы не подключены"
wait_control 300 || die "канал управления не ответил"
grep -q 'образы: ro virtio-blk /dev/vdc смонтирован' "$LOG1" || die "ISO не смонтирован"
grep -q 'образы: ro virtio-blk: запись запрещена (ro)' "$LOG1" || die "ISO не ro"
if grep -q '9p-шара steadimg' "$LOG1"; then die "9p-шара steadimg в консоли"; fi
note "docker и образы готовы"

ctl_log containerd "$TMP/containerd-boot1-before-freeze.log"
note "containerd.log до freeze: $(wc -l < "$TMP/containerd-boot1-before-freeze.log") строк"

echo "==> stead-snapshots sync (цепочки снапшотов ключ=chainID)"
ctl_ok snapshots 900
grep -q 'цепочки снапшотов: образов 1' "$LOG1" || { tail -n 40 "$LOG1"; die "нет итога stead-snapshots"; }

echo "==> stead-freeze freeze (демоны стоп, bind-mount'ы блобов сняты, vdb отмонтирован)"
ctl_ok freeze 1200
wait_log 'stead: freeze: ready' 120 || die "freeze не написал ready"
STATUS="$(ctl status 30)"
[ "$STATUS" = "ready" ] || die "stead-freeze status = $STATUS (ждали ready)"
grep -q "freeze: снимаю bind-mount'ы блобов образов" "$LOG1" || die "freeze не снимал bind-mount'ы"
grep -q "freeze: umount /var/lib/docker" "$LOG1" || die "freeze не делал umount"
if grep -q 'freeze: ошибка: umount' "$LOG1"; then
    tail -n 40 "$LOG1"; die "umount /var/lib/docker упал (EBUSY?)"
fi
note "freeze готов: vdb отмонтирован, ready на консоли"

echo "==> QMP stop: VCPU на паузе, диск данных чист"
qmp stop || die "QMP stop не удался"
kill -0 "$PID" 2>/dev/null || die "QEMU завершился после QMP stop"

echo "==> e2fsck -fn data.img (до ext4apply)"
e2fsck -fn "$DATA_IMG" > "$TMP/e2fsck-before-apply.log" 2>&1 \
    || { cat "$TMP/e2fsck-before-apply.log"; die "e2fsck -fn не чист до ext4apply"; }
note "e2fsck чист"

echo "==> достаю карту снапшотов с vdb и прогоняю stead-ext4apply"
debugfs -R "cat /stead-snapshots.map" "$DATA_IMG" > "$TMP/map" 2> "$TMP/debugfs-map.err" \
    || { cat "$TMP/debugfs-map.err"; die "не удалось прочитать карту снапшотов из data.img"; }
grep -q '^# stead-snapshots map v1' "$TMP/map" || { cat "$TMP/map"; die "карта не v1"; }
ROWS="$(awk '!/^#/ && NF == 7 {c++} END {print c+0}' "$TMP/map")"
[ "$ROWS" -eq 3 ] || { cat "$TMP/map"; die "в карте $ROWS строк, ждали 3 слоя"; }
note "карта: $ROWS слоя"
"$STEAD_EXT4APPLY" --map "$TMP/map" --ref "$CANON_REF" --list | sed 's/^/    /'

T0="$(date +%s)"
if ! "$STEAD_EXT4APPLY" --image "$DATA_IMG" --map "$TMP/map" --oci "$TMP/oci" \
        --ref "$CANON_REF" > "$TMP/ext4apply.log" 2>&1; then
    cat "$TMP/ext4apply.log"
    die "stead-ext4apply завершился с ошибкой"
fi
cat "$TMP/ext4apply.log" | sed 's/^/    /'
T1="$(date +%s)"
APPLY_SEC=$((T1 - T0))
if ! "$STEAD_EXT4APPLY" --image "$DATA_IMG" --map "$TMP/map" --oci "$TMP/oci" \
        --ref "$CANON_REF" --verify > "$TMP/ext4apply-verify.log" 2>&1; then
    cat "$TMP/ext4apply-verify.log"
    die "stead-ext4apply --verify не прошёл"
fi
note "ext4apply: $APPLY_SEC с, verify OK"

e2fsck -fn "$DATA_IMG" > "$TMP/e2fsck-after-apply.log" 2>&1 \
    || { cat "$TMP/e2fsck-after-apply.log"; die "e2fsck -fn не чист после ext4apply"; }
note "e2fsck после ext4apply чист"

snapshot_stats "$TMP/stats-before.txt"
note "статистика файлов снапшотов снята (10 файлов)"

echo "==> QMP cont + stead-freeze thaw (e2fsck/mount/prepare/containerd/dockerd)"
qmp cont || die "QMP cont не удался"
THAW_OFFSET="$(wc -c < "$LOG1")"
ctl_ok thaw 1800
wait_log_from "$THAW_OFFSET" 'stead: thaw: ready' 120 "$LOG1" || die "thaw не написал ready"
wait_log_from "$THAW_OFFSET" 'docker отвечает' "$THAW_TIMEOUT" "$LOG1" || die "docker не поднялся после thaw"
wait_log_from "$THAW_OFFSET" 'образы: готово' 300 "$LOG1" || die "образы не готовы после thaw"
tail -c +$((THAW_OFFSET + 1)) "$LOG1" > "$TMP/console-thaw.txt"
for pat in 'thaw: e2fsck -p' 'thaw: mount' 'thaw: подключаю блобы' 'thaw: старт containerd' 'thaw: старт dockerd' 'stead: thaw: ready'; do
    grep -q -- "$pat" "$TMP/console-thaw.txt" || die "в консоли thaw нет «$pat»"
done
if grep -q 'thaw: ошибка' "$TMP/console-thaw.txt"; then
    grep 'thaw: ошибка' "$TMP/console-thaw.txt"; die "thaw сообщил ошибку"
fi
note "thaw готов: e2fsck/mount/блобы/containerd/dockerd подняты"

ctl_log containerd "$TMP/containerd-boot1-after-thaw.log"
N_BEFORE="$(wc -l < "$TMP/containerd-boot1-after-thaw.log")"

echo "==> запускаю контейнер (после thaw)"
T0="$(date +%s)"
if ! python3 "$ROOT/scripts/guest-run-check.py" "$DOCKER_PORT" "$CANON_REF" \
        "$CHECK_CMD" "ext4-snapshots-ok" "$RUN_TIMEOUT" > "$TMP/run1.log" 2>&1; then
    cat "$TMP/run1.log"
    tail -n 40 "$LOG1"
    die "контейнер после thaw не отработал"
fi
cat "$TMP/run1.log" | sed 's/^/    /'
T1="$(date +%s)"
RUN1_SEC=$((T1 - T0))

ctl_log containerd "$TMP/containerd-boot1-after-run.log"
N_AFTER="$(wc -l < "$TMP/containerd-boot1-after-run.log")"
[ "$N_AFTER" -ge "$N_BEFORE" ] || die "containerd.log после запуска короче ($N_AFTER < $N_BEFORE)"
tail -n +$((N_BEFORE + 1)) "$TMP/containerd-boot1-after-run.log" > "$TMP/containerd-boot1-new-run.log"
if grep -aiE 'apply|extract|unpacker|ApplyLayer|diff layer' "$TMP/containerd-boot1-new-run.log"; then
    cat "$TMP/containerd-boot1-new-run.log"
    die "в новом логе containerd есть признаки распаковки слоя"
fi
note "containerd.log после thaw +$((N_AFTER - N_BEFORE)) строк, признаков apply/unpack нет"

echo "==> freeze после запуска, QMP quit, проверка диска и неизменности файлов снапшотов"
FRZ_OFFSET="$(wc -c < "$LOG1")"
ctl_ok freeze 1200
wait_log_from "$FRZ_OFFSET" 'stead: freeze: ready' 120 "$LOG1" || die "второй freeze не написал ready"
STATUS="$(ctl status 30)"
[ "$STATUS" = "ready" ] || die "status после второго freeze = $STATUS"
qmp quit >/dev/null 2>&1 || true
for _ in $(seq 1 40); do kill -0 "$PID" 2>/dev/null || break; sleep 0.5; done
kill "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true
PID=""

e2fsck -fn "$DATA_IMG" > "$TMP/e2fsck-after-run1.log" 2>&1 \
    || { cat "$TMP/e2fsck-after-run1.log"; die "e2fsck -fn не чист после run1"; }
debugfs -R "cat /stead-snapshots.map" "$DATA_IMG" 2>/dev/null > "$TMP/map-after-run1"
cmp -s "$TMP/map" "$TMP/map-after-run1" || die "карта снапшотов изменилась после run1"
snapshot_stats "$TMP/stats-after-run1.txt"
if ! diff -u "$TMP/stats-before.txt" "$TMP/stats-after-run1.txt" > "$TMP/stats-run1.diff"; then
    cat "$TMP/stats-run1.diff"
    die "файлы в snapshots/<id>/fs изменились после запуска контейнера"
fi
note "e2fsck чист, карта та же, 10 файлов снапшотов не переписаны (inode/mtime/ctime/size)"

echo "==> boot 2: холодный старт на том же data.img, ISO с испорченным блобом верхнего слоя"
DOCKER_PORT2="$(alloc_port)"
CONTROL_PORT2="$(alloc_port)"
QMP_PORT2="$(alloc_port)"
DOCKER_PORT="$DOCKER_PORT2"
CONTROL_PORT="$CONTROL_PORT2"
QMP_PORT="$QMP_PORT2"
start_guest "$LOG2" "$TMP/images-broken.iso" "$DOCKER_PORT2" "$CONTROL_PORT2" "$QMP_PORT2" second
wait_log 'docker отвечает' "$BOOT_TIMEOUT" "$LOG2" || die "boot 2: docker не поднялся"
wait_log 'образы: готово' 300 "$LOG2" || die "boot 2: образы не готовы"
wait_control 300 || die "boot 2: канал управления не ответил"
grep -q 'образы: образ уже на месте — пропускаю импорт' "$LOG2" \
    || { grep -a 'образы:' "$LOG2" | tail -20; die "boot 2: импорт не пропущен по метке"; }
note "boot 2: импорт пропущен по метке, блоб верхнего слоя в ISO заведомо невалиден"

ctl_log containerd "$TMP/containerd-boot2-before-run.log"
N2_BEFORE="$(wc -l < "$TMP/containerd-boot2-before-run.log")"

echo "==> запускаю контейнер на boot 2 (слой из блоба прочитать нельзя — должен сработать skip)"
T0="$(date +%s)"
if ! python3 "$ROOT/scripts/guest-run-check.py" "$DOCKER_PORT2" "$CANON_REF" \
        "$CHECK_CMD" "ext4-snapshots-ok" "$RUN_TIMEOUT" > "$TMP/run2.log" 2>&1; then
    cat "$TMP/run2.log"
    tail -n 50 "$LOG2"
    die "контейнер на boot 2 не отработал (containerd не пропустил слой?)"
fi
cat "$TMP/run2.log" | sed 's/^/    /'
T1="$(date +%s)"
RUN2_SEC=$((T1 - T0))

ctl_log containerd "$TMP/containerd-boot2-after-run.log"
N2_AFTER="$(wc -l < "$TMP/containerd-boot2-after-run.log")"
[ "$N2_AFTER" -ge "$N2_BEFORE" ] || die "boot 2: containerd.log короче"
tail -n +$((N2_BEFORE + 1)) "$TMP/containerd-boot2-after-run.log" > "$TMP/containerd-boot2-new-run.log"
if grep -aiE 'apply|extract|unpacker|ApplyLayer|invalid tar|corrupt' "$TMP/containerd-boot2-new-run.log"; then
    cat "$TMP/containerd-boot2-new-run.log"
    die "boot 2: в новом логе containerd есть признаки чтения/распаковки слоя"
fi
note "boot 2: containerd.log +$((N2_AFTER - N2_BEFORE)) строк, признаков apply/unpack нет"

FRZ2_OFFSET="$(wc -c < "$LOG2")"
ctl_ok freeze 1200
wait_log_from "$FRZ2_OFFSET" 'stead: freeze: ready' 120 "$LOG2" || die "boot 2: freeze не готов"
qmp quit >/dev/null 2>&1 || true
for _ in $(seq 1 40); do kill -0 "$PID2" 2>/dev/null || break; sleep 0.5; done
kill "$PID2" 2>/dev/null || true
wait "$PID2" 2>/dev/null || true
PID2=""

e2fsck -fn "$DATA_IMG" > "$TMP/e2fsck-after-run2.log" 2>&1 \
    || { cat "$TMP/e2fsck-after-run2.log"; die "e2fsck -fn не чист после run2"; }
snapshot_stats "$TMP/stats-after-run2.txt"
if ! diff -u "$TMP/stats-before.txt" "$TMP/stats-after-run2.txt" > "$TMP/stats-run2.diff"; then
    cat "$TMP/stats-run2.diff"
    die "файлы в snapshots/<id>/fs изменились после boot 2"
fi

echo
echo "E2E OK: containerd не распаковывает слои, контейнер запускается"
printf '  ext4apply на data.img: %s с\n' "$APPLY_SEC"
printf '  контейнер после thaw:  %s с\n' "$RUN1_SEC"
printf '  контейнер boot 2 (битый блоб верхнего слоя): %s с\n' "$RUN2_SEC"
printf '  containerd.log: новых строк после запуска +%s (thaw), +%s (boot 2), apply/unpack нет\n' \
    "$((N_AFTER - N_BEFORE))" "$((N2_AFTER - N2_BEFORE))"
printf '  snapshots/*/fs: 10 файлов, inode/mtime/ctime/size совпали до и после обоих запусков\n'
printf '  e2fsck -fn: чист до/после ext4apply, после run1 и run2; карта снапшотов не изменилась\n'
