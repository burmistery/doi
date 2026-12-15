#!/usr/bin/env bash
# Linux-прототип доставки OCI-образа с iPhone в гостя через ro virtio-blk:
# ISO 9660 level 3 + Joliet -> mount ro -> bind-mount блобов в content store
# containerd -> ctr images import --no-unpack -> docker images -> снимок
# состояния (QMP migrate в файл, восстановление -incoming) с ro-диском.
#
# Обёртка над scripts/guest-smoke.sh: собирает ISO из OCI-расклада
# (scripts/make-oci-iso.py) и включает ISO-режим смоука.
#
# Использование:
#   scripts/iso-virtio-blk-smoke.sh [<oci-layout-dir>]
# Переменные:
#   GUEST_SMOKE_ISO    — готовый ISO (тогда <oci-layout-dir> — только для index.json)
#   GUEST_SMOKE_INDEX  — OCI-расклад с index.json для сверки образов
#   GUEST_SMOKE_SNAPSHOT=0 — пропустить снимок/восстановление
#   QEMU_SYSTEM_AARCH64 / QEMU_LIBS — путь к qemu и его lib64 (для rpm-расклада)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

OCI="${1:-${GUEST_SMOKE_INDEX:-}}"
ISO="${GUEST_SMOKE_ISO:-}"
TMP=""
cleanup() { [ -z "$TMP" ] || rm -rf "$TMP"; }
trap cleanup EXIT

if [ -z "$ISO" ]; then
    [ -n "$OCI" ] || { echo "usage: $0 <oci-layout-dir || GUEST_SMOKE_ISO>" >&2; exit 2; }
    [ -f "$OCI/index.json" ] || { echo "FAIL: в $OCI нет index.json" >&2; exit 1; }
    TMP="$(mktemp -d "${TMPDIR:-/tmp}/iso-virtio-blk.XXXXXX")"
    ISO="$TMP/oci.iso"
    echo "==> собираю ISO из $OCI"
    python3 "$ROOT/scripts/make-oci-iso.py" "$OCI" "$ISO"
fi
[ -n "$OCI" ] || OCI="$(dirname "$ISO")"

# qemu-system-aarch64 из rpm-расклада в scratch (в PATH его нет): бинарник
# требует соседние lib64, поэтому задаём LD_LIBRARY_PATH только если QEMU не в PATH.
if [ -z "${QEMU_SYSTEM_AARCH64:-}" ] && ! command -v qemu-system-aarch64 >/dev/null 2>&1; then
    QR="${QEMU_RPM_ROOT:-$HOME/.hermes/profiles/dev3/cache/scratch/qemu-rpm/root}"
    if [ -x "$QR/usr/bin/qemu-system-aarch64" ]; then
        export QEMU_SYSTEM_AARCH64="$QR/usr/bin/qemu-system-aarch64"
        export LD_LIBRARY_PATH="$QR/usr/lib64:$QR/usr/lib64/qemu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
        echo "==> qemu: $QEMU_SYSTEM_AARCH64"
    fi
fi

exec env GUEST_SMOKE_ISO="$ISO" GUEST_SMOKE_INDEX="$OCI" \
    GUEST_SMOKE_SNAPSHOT="${GUEST_SMOKE_SNAPSHOT:-1}" \
    "$ROOT/scripts/guest-smoke.sh"
