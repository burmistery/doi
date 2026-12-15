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
# Каталог-шара через virtio-9p (read-only) — OCI-склад iPhone. Если задан,
# гость подключает образы с шары без docker load; иначе проверяется фолбэк.
SHARE="${GUEST_SMOKE_SHARE:-}"
# ISO с OCI-складом (ro virtio-blk ISO 9660+Joliet, как вариант 4 в
# docs/architecture/immutable-vm.md). Если задан, гость монтирует его вместо
# 9p, а смоук дополнительно проверяет снимок состояния и восстановление.
ISO="${GUEST_SMOKE_ISO:-}"
# Каталог OCI-расклада для сверки ожидаемых имён образов (обязателен с ISO).
INDEX_DIR="${GUEST_SMOKE_INDEX:-}"
DOCKER_PORT="${GUEST_SMOKE_DOCKER_PORT:-}"
QMP_PORT="${GUEST_SMOKE_QMP_PORT:-}"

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
BIOS="${GUEST_SMOKE_BIOS:-$RES/bios}"
if [ ! -d "$BIOS" ] && [ -d "$HOME/.cache/stead/engine/bios" ]; then
    BIOS="$HOME/.cache/stead/engine/bios"
fi
[ -d "$BIOS" ] || die "нет $BIOS (BIOS для QEMU, см. scripts/fetch-engine.sh)"
if [ -n "$SHARE" ] && [ ! -d "$SHARE" ]; then
    die "GUEST_SMOKE_SHARE=$SHARE — нет такого каталога"
fi
if [ -n "$ISO" ] && [ ! -f "$ISO" ]; then
    die "GUEST_SMOKE_ISO=$ISO — нет такого файла"
fi
if [ -n "$ISO" ] && [ -z "$INDEX_DIR" ]; then
    INDEX_DIR="$SHARE"
fi
if [ -n "$ISO" ] && { [ -z "$INDEX_DIR" ] || [ ! -f "$INDEX_DIR/index.json" ]; }; then
    die "с GUEST_SMOKE_ISO нужен GUEST_SMOKE_INDEX с index.json"
fi
if { [ -n "$SHARE" ] || [ -n "$ISO" ]; } && [ -z "$DOCKER_PORT" ]; then
    DOCKER_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
fi
if [ -n "$ISO" ] && [ -z "$QMP_PORT" ]; then
    QMP_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/guest-smoke.XXXXXX")"
LOG="$TMP/console.log"
PID=""
cleanup() {
    if [ -n "${GUEST_SMOKE_LOG_COPY:-}" ] && [ -f "$LOG" ]; then
        cp "$LOG" "$GUEST_SMOKE_LOG_COPY" 2>/dev/null || true
    fi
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
NETDEV="user,id=net0"
if [ -n "$DOCKER_PORT" ]; then
    NETDEV="$NETDEV,hostfwd=tcp:127.0.0.1:$DOCKER_PORT-:2375"
fi
QEMU_ARGS=(
    -M virt -cpu max -accel tcg,thread=single -smp 2 -m 1024
    -nographic -monitor none
    -kernel "$RES/vmlinuz"
    -initrd "$RES/initramfs-virt"
    -append "console=ttyAMA0 root=/dev/vda rw loglevel=7"
    -drive "file=$TMP/guest.img,if=virtio,format=raw,cache=writeback,id=root"
    -drive "file=$TMP/data.img,if=virtio,format=raw,cache=writeback,id=data"
    -netdev "$NETDEV"
    -device virtio-net-pci,netdev=net0
)
if [ -n "$SHARE" ]; then
    QEMU_ARGS+=(-virtfs "local,path=$SHARE,mount_tag=steadimg,security_model=none,readonly=on")
fi
if [ -n "$ISO" ]; then
    QEMU_ARGS+=(-drive "file=$ISO,if=virtio,format=raw,readonly=on,id=images")
fi
if [ -n "$QMP_PORT" ]; then
    QEMU_ARGS+=(-qmp "tcp:127.0.0.1:$QMP_PORT,server=on,wait=off")
fi

start_guest() { # $1 — файл журнала, $2 — снимок для -incoming (необязателен)
    local log="$1" snap="${2:-}" args=("${QEMU_ARGS[@]}")
    if [ -n "$snap" ]; then
        args+=(-incoming "file:$snap")
    fi
    "$QEMU" "${args[@]}"             -L "$BIOS" >"$log" 2>&1 &
    PID=$!
}
start_guest "$LOG"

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

# Образы из OCI-расклада (ro virtio-blk ISO или 9p-шара): проверяем, что
# блобы подключены bind-mount'ом, образ появился в Docker без docker load и
# контейнер запускается. Без источника — что путь импорта не сломан (фолбэк).
if [ -n "$SHARE" ] || [ -n "$ISO" ]; then
    SOURCE="${INDEX_DIR:-$SHARE}"
    DEADLINE=$(( $(date +%s) + 30 ))
    while now=$(date +%s); [ "$now" -lt "$DEADLINE" ]; do
        grep -q 'образы: готово' "$LOG" && break
        sleep 1
    done
    if [ -n "$ISO" ]; then
        grep -q 'образы: ro virtio-blk /dev/vdc смонтирован' "$LOG" \
            || { tail -n 40 "$LOG"; die "ro virtio-blk с ISO не смонтирован в гостя"; }
        grep -q 'образы: ro virtio-blk: запись запрещена (ro)' "$LOG" \
            || { tail -n 40 "$LOG"; die "ro virtio-blk доступен на запись (ожидалось ro)"; }
        if grep -q '9p-шара steadimg смонтирована' "$LOG"; then
            tail -n 40 "$LOG"; die "9p-шара смонтирована вместе с ro virtio-blk (не должна)"
        fi
    fi
    if [ -n "$SHARE" ]; then
        grep -q '9p-шара steadimg смонтирована (ro)' "$LOG" \
            || { tail -n 40 "$LOG"; die "9p-шара steadimg не смонтирована в гостя"; }
        grep -q '9p-шара steadimg: запись запрещена (ro)' "$LOG" \
            || { tail -n 40 "$LOG"; die "9p-шара steadimg доступна на запись (ожидалось ro)"; }
    fi
    grep -q 'образы: готово' "$LOG" \
        || { tail -n 60 "$LOG"; die "образы не подключены (нет «образы: готово»)"; }
    grep -aE 'образы:|9p-шара steadimg' "$LOG" | tr -d '\r' | sed 's/^/    /'
    python3 "$ROOT/scripts/guest-smoke-docker.py" "$DOCKER_PORT" "$SOURCE" \
        || die "образы из расклада не видны в Docker / контейнер не запускается"
else
    grep -q '9p-шара steadimg не смонтирована' "$LOG" \
        || { tail -n 40 "$LOG"; die "без шары нет признака фолбэка на docker load"; }
    echo "OK: фолбэк — шары нет, гость поднялся и работает через docker load"
fi

# Снимок и восстановление с ro virtio-blk (вариант 4): шим снимает состояние
# QMP `migrate` в файл `snapshot.golden`/`snapshot.temp` и восстанавливает
# через `-incoming file:...`. Блочный диск снимок ломать не должен.
if [ -n "$ISO" ] && [ "${GUEST_SMOKE_SNAPSHOT:-1}" = 1 ]; then
    SNAP_DIR="$TMP/snap"
    mkdir -p "$SNAP_DIR"
    # Полный снимок QEMU включает и данные блочных дисков: восстановление
    # (-incoming) перезаписывает guest.img состоянием на момент снимка. Поэтому
    # для проверки неизменяемости корня в режиме снимка базой берём хэш прямо
    # перед снимком, а не после распаковки.
    GUEST_SHA_BEFORE="$(sha256sum "$TMP/guest.img" | cut -d' ' -f1)"
    echo "==> снимок состояния (migrate в file:) с ro virtio-blk"
    python3 "$ROOT/scripts/guest-smoke-qmp.py" "$QMP_PORT" save "$SNAP_DIR/snapshot.temp" \
        || { tail -n 40 "$LOG"; die "снимок состояния с ro virtio-blk не записался"; }
    mv "$SNAP_DIR/snapshot.temp" "$SNAP_DIR/snapshot.golden"
    python3 "$ROOT/scripts/guest-smoke-qmp.py" "$QMP_PORT" save "$SNAP_DIR/snapshot.temp" \
        || { tail -n 40 "$LOG"; die "повторный снимок (snapshot.temp) не записался"; }
    ls -l "$SNAP_DIR/snapshot.golden" "$SNAP_DIR/snapshot.temp" | sed 's/^/    /'

    restore_from() { # $1 — снимок, $2 — имя для журнала
        local snap="$1" name="$2" rlog="$TMP/console-$2.log"
        echo "==> восстанавливаю $name"
        if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
            python3 "$ROOT/scripts/guest-smoke-qmp.py" "$QMP_PORT" quit >/dev/null 2>&1 || true
            for _ in $(seq 1 20); do kill -0 "$PID" 2>/dev/null || break; sleep 0.5; done
            kill "$PID" 2>/dev/null || true
            wait "$PID" 2>/dev/null || true
        fi
        PID=""
        start_guest "$rlog" "$snap"
        python3 "$ROOT/scripts/guest-smoke-qmp.py" "$QMP_PORT" wait-incoming 180 \
            || { tail -n 40 "$rlog"; die "восстановление $name не завершилось (-incoming)"; }
        python3 "$ROOT/scripts/guest-smoke-qmp.py" "$QMP_PORT" cont \
            || { tail -n 40 "$rlog"; die "гость не продолжен после восстановления $name"; }
        python3 "$ROOT/scripts/guest-smoke-docker.py" "$DOCKER_PORT" "$SOURCE" \
            || { tail -n 60 "$rlog"; die "после восстановления $name образ/контейнер не работают"; }
        echo "OK: снимок $name восстановлен, образ в docker images и контейнер работают"
    }
    restore_from "$SNAP_DIR/snapshot.golden" golden
    restore_from "$SNAP_DIR/snapshot.temp" temp
fi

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

if [ -n "$QMP_PORT" ]; then
    python3 "$ROOT/scripts/guest-smoke-qmp.py" "$QMP_PORT" quit >/dev/null 2>&1 || true
fi
if [ -n "$PID" ]; then
    for _ in $(seq 1 20); do kill -0 "$PID" 2>/dev/null || break; sleep 0.5; done
    kill "$PID" 2>/dev/null || true
    wait "$PID" 2>/dev/null || true
    PID=""
fi
GUEST_SHA_AFTER="$(sha256sum "$TMP/guest.img" | cut -d' ' -f1)"
[ "$GUEST_SHA_BEFORE" = "$GUEST_SHA_AFTER" ] \
    || die "guest.img изменился за прогон: $GUEST_SHA_BEFORE → $GUEST_SHA_AFTER"
echo "OK: immutable root — / ro, запись в / запрещена, sha256 guest.img не изменился"
