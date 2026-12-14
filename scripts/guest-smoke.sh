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
DOCKER_PORT="${GUEST_SMOKE_DOCKER_PORT:-}"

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
if [ -n "$SHARE" ] && [ ! -d "$SHARE" ]; then
    die "GUEST_SMOKE_SHARE=$SHARE — нет такого каталога"
fi
if [ -n "$SHARE" ] && [ -z "$DOCKER_PORT" ]; then
    DOCKER_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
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
"$QEMU" "${QEMU_ARGS[@]}" -L "$RES/bios" >"$LOG" 2>&1 &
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

# Образы с 9p-шары: проверяем, что блобы подключены bind-mount'ом, образ
# появился в Docker без docker load и контейнер запускается. Либо (без шары)
# что путь импорта не сломан — гость дошёл до ready с фолбэком на docker load.
if [ -n "$SHARE" ]; then
    DEADLINE=$(( $(date +%s) + 30 ))
    while now=$(date +%s); [ "$now" -lt "$DEADLINE" ]; do
        grep -q 'образы: готово' "$LOG" && break
        sleep 1
    done
    grep -q '9p-шара steadimg смонтирована (ro)' "$LOG" \
        || { tail -n 40 "$LOG"; die "9p-шара steadimg не смонтирована в гостя"; }
    grep -q '9p-шара steadimg: запись запрещена (ro)' "$LOG" \
        || { tail -n 40 "$LOG"; die "9p-шара steadimg доступна на запись (ожидалось ro)"; }
    grep -q 'образы: готово' "$LOG" \
        || { tail -n 60 "$LOG"; die "образы с 9p не подключены (нет «образы: готово»)"; }
    grep -aE 'образы:|9p-шара steadimg' "$LOG" | tr -d '\r' | sed 's/^/    /'
    python3 - "$DOCKER_PORT" "$SHARE" <<'PY'
import json, sys, time, urllib.request, urllib.error
port, share = sys.argv[1], sys.argv[2]
base = f"http://127.0.0.1:{port}"

def api(method, path, body=None, timeout=180):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(base + path, data=data, method=method)
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.read()
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode("utf-8", "replace")[:1000]
        raise RuntimeError(f"{method} {path}: HTTP {exc.code} {detail}") from None

def canon(ref):
    if "/" not in ref:
        return "docker.io/library/" + ref
    first = ref.split("/")[0]
    if "." in first or ":" in first or first == "localhost":
        return ref
    return "docker.io/" + ref

idx = json.load(open(share + "/index.json"))
expected = []
for d in idx.get("manifests", []):
    ref = (d.get("annotations") or {}).get("org.opencontainers.image.ref.name")
    if ref:
        expected.append(ref)
if not expected:
    print("FAIL: в share/index.json нет ref.name", file=sys.stderr)
    sys.exit(1)

deadline = time.time() + 120
tags = []
while time.time() < deadline:
    try:
        images = json.loads(api("GET", "/images/json", timeout=60))
        tags = [t for img in images for t in (img.get("RepoTags") or [])]
        have = {canon(t) for t in tags}
        if all(canon(e) in have for e in expected):
            break
    except Exception as exc:
        tags = [f"ошибка API: {exc}"]
    time.sleep(3)
have = {canon(t) for t in tags}
missing = [e for e in expected if canon(e) not in have]
if missing:
    print(f"FAIL: образов нет в docker images: {missing}; есть: {tags}", file=sys.stderr)
    sys.exit(1)
print(f"OK: образы в Docker без docker load: {expected}")

image = expected[0]
started = time.time()
cid = json.loads(api("POST", "/containers/create?name=stead-smoke",
                     {"Image": image, "Entrypoint": ["/bin/sh"],
                      "Cmd": ["-c", "echo smoke-ok"]}))["Id"]
api("POST", f"/containers/{cid}/start")
deadline = time.time() + 300
state = {}
while time.time() < deadline:
    state = json.loads(api("GET", f"/containers/{cid}/json", timeout=60)).get("State", {})
    if not state.get("Running"):
        break
    time.sleep(3)
logs = api("GET", f"/containers/{cid}/logs?stdout=1&stderr=1", timeout=60)
api("DELETE", f"/containers/{cid}?force=1")
elapsed = int(time.time() - started)
if b"smoke-ok" not in logs or state.get("ExitCode") != 0:
    print(f"FAIL: контейнер {image} не отработал: state={state} logs={logs[:300]!r}", file=sys.stderr)
    sys.exit(1)
print(f"OK: контейнер {image} запустился и вышел с 0, echo smoke-ok за {elapsed} с")
PY
else
    grep -q '9p-шара steadimg не смонтирована' "$LOG" \
        || { tail -n 40 "$LOG"; die "без шары нет признака фолбэка на docker load"; }
    echo "OK: фолбэк — шары нет, гость поднялся и работает через docker load"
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

kill "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true
PID=""
GUEST_SHA_AFTER="$(sha256sum "$TMP/guest.img" | cut -d' ' -f1)"
[ "$GUEST_SHA_BEFORE" = "$GUEST_SHA_AFTER" ] \
    || die "guest.img изменился за прогон: $GUEST_SHA_BEFORE → $GUEST_SHA_AFTER"
echo "OK: immutable root — / ro, запись в / запрещена, sha256 guest.img не изменился"
