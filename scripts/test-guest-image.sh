#!/usr/bin/env bash
# Тест образа гостя (scripts/verify-guest-image.py) и того, что он ловит.
#
# Проверяет три вещи:
#   1) синтетический образ БЕЗ `dev` валит проверку (тест ловит отсутствие dev);
#   2) тот же образ с `dev` проходит (проверка не ругается на пустом месте);
#   3) настоящий собранный образ проходит проверку целиком.
#
# В CI запускается после `guest/build.sh && scripts/prepare-guest.sh`.
#   ./scripts/test-guest-image.sh [<путь к guest.img.zlib>]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERIFY="$ROOT/scripts/verify-guest-image.py"
IMAGE="${1:-$ROOT/App/Resources/guest.img.zlib}"

[ -x "$VERIFY" ] || { printf 'нет %s\n' "$VERIFY" >&2; exit 1; }
for tool in debugfs mke2fs python3; do
    command -v "$tool" >/dev/null 2>&1 || { printf 'нет утилиты %s\n' "$tool" >&2; exit 1; }
done

TMP="$(mktemp -d)"
cleanup() {
    chmod -R u+w "$TMP" 2>/dev/null || true
    rm -rf "$TMP"
}
trap cleanup EXIT

fails=0
ok()  { printf 'ok   — %s\n' "$*"; }
bad() { printf 'FAIL — %s\n' "$*" >&2; fails=$((fails+1)); }

# Синтетический rootfs: всё, что проверяет verify-guest-image.py, с флагом
# наличия dev. Строится в ext4 на 8 МБ и сжимается zlib — как настоящий образ.
make_image() { # $1 — каталог, $2 — путь к .zlib, $3 — with|without-dev
    local dir="$1" out="$2" dev="$3"
    mkdir -p "$dir/etc/init.d" "$dir/etc/network" \
        "$dir/etc/runlevels/default" "$dir/etc/runlevels/boot" "$dir/usr/bin"
    cp "$ROOT/guest/init/interfaces" "$dir/etc/network/interfaces"
    cp "$ROOT/guest/init/hostname" "$dir/etc/hostname"
    install -m 0755 "$ROOT/guest/init/stead-data" "$dir/etc/init.d/stead-data"
    install -m 0755 "$ROOT/guest/init/stead-lockdown" "$dir/etc/init.d/stead-lockdown"
    install -m 0755 "$ROOT/guest/init/stead-docker" "$dir/etc/init.d/stead-docker"
    install -m 0755 "$ROOT/guest/init/stead-status" "$dir/etc/init.d/stead-status"
    install -m 0755 "$ROOT/guest/init/stead-control" "$dir/etc/init.d/stead-control"
    install -m 0755 "$ROOT/guest/init/stead-images" "$dir/etc/init.d/stead-images"
    mkdir -p "$dir/usr/local/bin" "$dir/var/lib/docker"
    install -m 0755 "$ROOT/guest/init/stead-control-handler" "$dir/usr/local/bin/stead-control-handler"
    install -m 0755 "$ROOT/guest/init/stead-images-import" "$dir/usr/local/bin/stead-images-import"
    install -m 0755 "$ROOT/guest/init/stead-snapshots" "$dir/usr/local/bin/stead-snapshots"
    install -m 0755 "$ROOT/guest/init/stead-freeze" "$dir/usr/local/bin/stead-freeze"
    ln -sfn /var/lib/docker/containerd "$dir/var/lib/containerd"
    if [ "$dev" = with-dev ]; then
        install -m 0755 "$ROOT/guest/init/dev" "$dir/etc/init.d/dev"
    fi
    for svc in hwdrivers machine-id; do
        printf '#!/sbin/openrc-run\ndepend() { need dev; }\n' >"$dir/etc/init.d/$svc"
        chmod 0755 "$dir/etc/init.d/$svc"
    done
    for svc in stead-data stead-docker stead-status stead-lockdown stead-control stead-images; do
        ln -sfn "/etc/init.d/$svc" "$dir/etc/runlevels/default/$svc"
    done
    printf '#!/bin/sh\nexit 0\n' >"$dir/usr/bin/dockerd"
    printf '#!/bin/sh\nexit 0\n' >"$dir/usr/bin/containerd"
    printf '#!/bin/sh\nexit 0\n' >"$dir/usr/bin/ctr"
    chmod 0755 "$dir/usr/bin/dockerd" "$dir/usr/bin/containerd" "$dir/usr/bin/ctr"

    local raw="$TMP/fake-$(basename "$out").img"
    truncate -s 8M "$raw"
    mke2fs -q -t ext4 -d "$dir" -F "$raw"
    python3 -c 'import sys, zlib; open(sys.argv[2], "wb").write(zlib.compress(open(sys.argv[1], "rb").read(), 1))' \
        "$raw" "$out"
    rm -f "$raw"
}

set +e
OUT="$(python3 "$VERIFY" --root "$ROOT" "$TMP/none.zlib" 2>&1)"
CODE=$?
set -e
if [ "$CODE" -ne 0 ] && grep -q 'нет образа' <<< "$OUT"; then
    ok "отсутствующий образ — код $CODE"
else
    bad "отсутствующий образ: код $CODE, вывод: $OUT"
fi

make_image "$TMP/root-without" "$TMP/without-dev.zlib" without-dev
set +e
OUT="$(python3 "$VERIFY" --root "$ROOT" "$TMP/without-dev.zlib" 2>&1)"
CODE=$?
set -e
if [ "$CODE" -ne 0 ] && grep -q '/etc/init.d/dev' <<< "$OUT"; then
    ok "образ без dev не проходит проверку (код $CODE, dev назван)"
else
    bad "образ без dev ДОЛЖЕН падать: код $CODE, вывод: $OUT"
fi

make_image "$TMP/root-with" "$TMP/with-dev.zlib" with-dev
set +e
OUT="$(python3 "$VERIFY" --root "$ROOT" "$TMP/with-dev.zlib" 2>&1)"
CODE=$?
set -e
if [ "$CODE" -eq 0 ] && grep -q 'образ гостя проверен' <<< "$OUT"; then
    ok "образ с dev проходит проверку"
else
    bad "образ с dev: код $CODE, вывод: $OUT"
fi

if [ ! -f "$IMAGE" ]; then
    if [ -f "$ROOT/dist/guest/rootfs.tar.zst" ] || [ -d "$ROOT/dist/apks" ]; then
        # Локальная сборка без App/Resources: доготовим образ из dist/guest.
        ( cd "$ROOT" && ./scripts/prepare-guest.sh )
        IMAGE="$ROOT/App/Resources/guest.img.zlib"
    else
        bad "нет собранного образа $IMAGE (сначала ./scripts/prepare-guest.sh)"
        IMAGE=""
    fi
fi
if [ -n "$IMAGE" ]; then
    set +e
    OUT="$(python3 "$VERIFY" --root "$ROOT" "$IMAGE" 2>&1)"
    CODE=$?
    set -e
    if [ "$CODE" -eq 0 ] && grep -q 'образ гостя проверен' <<< "$OUT"; then
        ok "собранный образ ($(basename "$IMAGE")) проходит проверку целиком"
    else
        bad "собранный образ: код $CODE, вывод: $OUT"
    fi
fi

if [ "$fails" -ne 0 ]; then
    printf '\n%d проверок не прошло\n' "$fails" >&2
    exit 1
fi
printf '\nвсе проверки прошли\n'
