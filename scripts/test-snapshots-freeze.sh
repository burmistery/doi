#!/usr/bin/env bash
# Юнит-тест гостевых скриптов `guest/init/stead-snapshots` и
# `guest/init/stead-freeze` без гостя: ctr/rc-service/sync/umount/e2fsck/mount —
# стабы с логом вызовов.
#   - chainID считается как в containerd (identity.ChainIDs);
#   - для отсутствующих снапшотов prepare/commit с ключом=chainID и родителем;
#   - карта «chainID ↔ id снапшота/слой» пишется на диск данных;
#   - повторный запуск идемпотентен (никаких prepare/commit, карта цела);
#   - freeze: dockerd → containerd → sync → umount → ready для хоста;
#   - thaw: e2fsck -p → mount → containerd → dockerd; при отказе e2fsck — -fy,
#     без mount/старта.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SNAP_SCRIPT="$ROOT/guest/init/stead-snapshots"
FREEZE_SCRIPT="$ROOT/guest/init/stead-freeze"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fails=0
ok()  { printf 'ok   — %s\n' "$*"; }
bad() { printf 'FAIL — %s\n' "$*" >&2; fails=$((fails+1)); }

sha256_hex() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum | awk '{print $1}'
    else
        shasum -a 256 | awk '{print $1}'
    fi
}

H="$(printf '1%.0s' $(seq 1 64))"
C="$(printf '2%.0s' $(seq 1 64))"
D1="sha256:$(printf 'a%.0s' $(seq 1 64))"
D2="sha256:$(printf 'b%.0s' $(seq 1 64))"
C0="$D1"
C1="sha256:$(printf '%s %s' "$C0" "$D2" | sha256_hex)"
REF="docker.io/library/it-tools:latest"

# --- окружение для stead-snapshots -------------------------------------------
OCI="$TMP/oci"
DOCKER="$TMP/docker"
SNAP_ROOT="$DOCKER/containerd/io.containerd.snapshotter.v1.overlayfs"
MAP="$DOCKER/stead-snapshots.map"
CTRLOG="$TMP/ctr.log"
SNAP_LIST="$TMP/snapshots.list"
NEXTID="$TMP/next.id"
SLOG="$TMP/snap.log"
SCONSOLE="$TMP/snap.console"
mkdir -p "$OCI/blobs/sha256" "$SNAP_ROOT/snapshots" "$TMP/bin"
printf 'KEY\tPARENT\tKIND\n' >"$SNAP_LIST"
printf '7\n' >"$NEXTID"

printf '{"schemaVersion":2,"manifests":[{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"sha256:%s","size":10,"annotations":{"org.opencontainers.image.ref.name":"it-tools:latest"}}]}' "$H" >"$OCI/index.json"
printf '{"schemaVersion":2}' >"$OCI/oci-layout"
printf '{"config":{"digest":"sha256:%s"},"layers":[{"digest":"sha256:%s"},{"digest":"sha256:%s"}]}' "$C" "$D1" "$D2" >"$OCI/blobs/sha256/$H"
printf '{"rootfs":{"type":"layers","diff_ids":["%s","%s"]}}' "$D1" "$D2" >"$OCI/blobs/sha256/$C"

cat >"$TMP/bin/ctr" <<EOF
#!/bin/sh
echo "ctr \$*" >>"$CTRLOG"
case " \$* " in
    *" snapshots "*" ls "*)
        cat "$SNAP_LIST" 2>/dev/null
        ;;
    *" snapshots "*" prepare "*)
        id=\$(cat "$NEXTID" 2>/dev/null || echo 7)
        mkdir -p "$SNAP_ROOT/snapshots/\$id/fs"
        echo \$((id + 1)) >"$NEXTID"
        ;;
    *" snapshots "*" commit "*)
        prev=""; last=""
        for a in "\$@"; do prev="\$last"; last="\$a"; done
        printf '%s <nil> committed\n' "\$prev" >>"$SNAP_LIST"
        ;;
esac
exit 0
EOF
chmod +x "$TMP/bin/ctr"

run_snap() {
    : >"$CTRLOG"
    PATH="$TMP/bin:$PATH" \
        STEAD_SNAPSHOTS_OCI="$OCI" \
        STEAD_SNAPSHOTS_CTR_SOCK="$TMP/ctr.sock" \
        STEAD_SNAPSHOTS_NAMESPACE=moby \
        STEAD_SNAPSHOTS_SNAPSHOTTER=overlayfs \
        STEAD_SNAPSHOTS_DOCKER="$DOCKER" \
        STEAD_SNAPSHOTS_ROOT="$SNAP_ROOT" \
        STEAD_SNAPSHOTS_MAP="$MAP" \
        STEAD_SNAPSHOTS_LOG="$SLOG" \
        STEAD_SNAPSHOTS_CONSOLE="$SCONSOLE" \
        sh "$SNAP_SCRIPT" sync
}

# 1. Первый запуск: prepare+commit обоих слоёв, правильные ключи и родители.
if run_snap >/dev/null; then ok "stead-snapshots: первый запуск успешен"; else bad "stead-snapshots: первый запуск упал"; fi

CTR_ACTIVE0="stead-extract-${C0#sha256:}"
CTR_ACTIVE1="stead-extract-${C1#sha256:}"
grep -qF " snapshots --snapshotter overlayfs prepare $CTR_ACTIVE0" "$CTRLOG" \
    && ok "слой 0: prepare без родителя" || bad "слой 0: нет prepare с ключом извлечения"
grep -qF "prepare $CTR_ACTIVE0 $C0" "$CTRLOG" \
    && bad "слой 0: prepare не должен иметь родителя" || ok "слой 0: родителя нет"
grep -qF " snapshots --snapshotter overlayfs commit $C0 $CTR_ACTIVE0" "$CTRLOG" \
    && ok "слой 0: commit с ключом=chainID=$C0" || bad "слой 0: commit с ключом=chainID не найден"
grep -qF "prepare $CTR_ACTIVE1 $C0" "$CTRLOG" \
    && ok "слой 1: prepare с родителем chainID слоя 0" || bad "слой 1: prepare с родителем не найден"
grep -qF "commit $C1 $CTR_ACTIVE1" "$CTRLOG" \
    && ok "слой 1: commit ключ=$C1 (chainID(chain0|diff1))" || bad "слой 1: commit с ключом chainID не найден"
[ "$C1" != "$D2" ] && ok "chainID слоя 1 — хеш пары, а не diff_id" || bad "chainID слоя 1 совпал с diff_id"

# 2. Карта на диске данных: id снапшотов, chainID, слой, родитель.
[ -f "$MAP" ] && ok "карта записана на диск данных ($MAP)" || bad "карты нет"
line0="$(awk -F '\t' -v c="$C0" '$1 == c {print; exit}' "$MAP" 2>/dev/null || true)"
line1="$(awk -F '\t' -v c="$C1" '$1 == c {print; exit}' "$MAP" 2>/dev/null || true)"
IFS=$'\t' read -r m_chain m_id m_fs m_diff m_idx m_parent m_ref <<<"$line0"
[ "$m_id" = "7" ] && ok "карта: слой 0 id=7" || bad "карта: слой 0 id=${m_id:-нет}"
[ "$m_fs" = "containerd/io.containerd.snapshotter.v1.overlayfs/snapshots/7/fs" ] \
    && ok "карта: fs_path слоя 0 указывает на snapshots/7/fs" || bad "карта: fs_path=${m_fs:-нет}"
[ "$m_diff" = "$D1" ] && [ "$m_idx" = "0" ] && [ "$m_parent" = "-" ] \
    && ok "карта: слой 0 diff_id/layer_index=0/parent=-" || bad "карта: слой 0 поля ($line0)"
[ "$m_ref" = "$REF" ] && ok "карта: canonical-ref образа" || bad "карта: ref=${m_ref:-нет}"
IFS=$'\t' read -r m_chain m_id m_fs m_diff m_idx m_parent m_ref <<<"$line1"
[ "$m_id" = "8" ] && [ "$m_diff" = "$D2" ] && [ "$m_idx" = "1" ] && [ "$m_parent" = "$C0" ] \
    && ok "карта: слой 1 id=8, diff_id, parent=chainID слоя 0" || bad "карта: слой 1 поля ($line1)"

# 3. Идемпотентность: второй запуск не делает prepare/commit, карта не ломается.
cp "$MAP" "$TMP/map.before"
if run_snap >/dev/null; then ok "повторный запуск успешен"; else bad "повторный запуск упал"; fi
grep -q " snapshots .* prepare " "$CTRLOG" && bad "идемпотентность: prepare на втором запуске" || ok "идемпотентность: prepare не вызывается"
grep -q " snapshots .* commit " "$CTRLOG" && bad "идемпотентность: commit на втором запуске" || ok "идемпотентность: commit не вызывается"
cmp -s "$MAP" "$TMP/map.before" && ok "идемпотентность: карта не изменилась" || bad "идемпотентность: карта изменилась"
grep -q "создано 0, уже было 2" "$SLOG" && ok "идемпотентность: лог знает об обоих существующих" || bad "идемпотентность: нет строки итога"

# --- окружение для stead-freeze ----------------------------------------------
FLOG="$TMP/freeze.log"
FCONSOLE="$TMP/freeze.console"
FSTATE="$TMP/run/stead-freeze"
FMOUNT="$TMP/vdb-mnt"
FDEV="/dev/vdb-test"
mkdir -p "$TMP/fbin" "$FMOUNT"
cat >"$TMP/fbin/rc-service" <<EOF
#!/bin/sh
echo "rc-service \$*" >>"$FLOG"
exit 0
EOF
cat >"$TMP/fbin/sync" <<EOF
#!/bin/sh
echo "sync" >>"$FLOG"
exit 0
EOF
cat >"$TMP/fbin/umount" <<EOF
#!/bin/sh
echo "umount \$*" >>"$FLOG"
exit 0
EOF
cat >"$TMP/fbin/mount" <<EOF
#!/bin/sh
echo "mount \$*" >>"$FLOG"
exit 0
EOF
cat >"$TMP/fbin/e2fsck" <<EOF
#!/bin/sh
echo "e2fsck \$*" >>"$FLOG"
exit "\${E2FSCK_RC:-0}"
EOF
cat >"$TMP/fbin/pidof" <<'EOF'
#!/bin/sh
exit 1
EOF
cat >"$TMP/fbin/stead-images-import" <<EOF
#!/bin/sh
echo "images-import \\$*" >>"$FLOG"
exit 0
EOF
chmod +x "$TMP/fbin/"*

run_freeze() {
    PATH="$TMP/fbin:$PATH" \
        STEAD_FREEZE_DEV="$FDEV" \
        STEAD_FREEZE_MOUNT="$FMOUNT" \
        STEAD_FREEZE_STATE="$FSTATE" \
        STEAD_FREEZE_LOG="$FLOG" \
        STEAD_FREEZE_CONSOLE="$FCONSOLE" \
        STEAD_FREEZE_IMAGES_SCRIPT="$TMP/fbin/stead-images-import" \
        sh "$FREEZE_SCRIPT" "$@"
}
line_no() { grep -nF "$1" "$FLOG" | head -1 | cut -d: -f1; }

# 4. Freeze: порядок docker → containerd → sync → umount, затем ready хосту.
: >"$FLOG"; : >"$FCONSOLE"
if run_freeze freeze >/dev/null; then ok "freeze: завершился успешно"; else bad "freeze: упал"; fi
n_docker="$(line_no "rc-service stead-docker stop")"
n_containerd="$(line_no "rc-service containerd stop")"
n_sync="$(line_no "sync")"
n_cleanup="$(line_no "images-import cleanup")"
n_umount="$(line_no "umount $FMOUNT")"
[ -n "$n_docker" ] && [ -n "$n_containerd" ] && [ -n "$n_sync" ] && [ -n "$n_cleanup" ] && [ -n "$n_umount" ] \
    && [ "$n_docker" -lt "$n_containerd" ] && [ "$n_containerd" -lt "$n_sync" ] \
    && [ "$n_sync" -lt "$n_cleanup" ] && [ "$n_cleanup" -lt "$n_umount" ] \
    && ok "freeze: порядок dockerd → containerd → sync → снятие bind-mount'ов блобов → umount" \
    || bad "freeze: неверный порядок ($n_docker/$n_containerd/$n_sync/$n_cleanup/$n_umount)"
grep -q "rc-service containerd start\|rc-service stead-docker start" "$FLOG" \
    && bad "freeze: не должен стартовать службы" || ok "freeze: службы не стартуют"
grep -q "e2fsck\|mount -t" "$FLOG" && bad "freeze: не должен трогать ФС" || ok "freeze: e2fsck/mount не вызываются"
[ -f "$FSTATE/ready" ] && ok "freeze: файл готовности создан" || bad "freeze: нет файла готовности"
[ "$(tail -1 "$FCONSOLE")" = "stead: freeze: ready" ] \
    && ok "freeze: хосту сообщено (stead: freeze: ready)" || bad "freeze: нет сообщения ready в консоли"
run_freeze status >/dev/null && ok "freeze: status=ready" || bad "freeze: status не ready"

# 5. Thaw: e2fsck -p → mount → containerd → dockerd; ready снят.
: >"$FLOG"; : >"$FCONSOLE"
if run_freeze thaw >/dev/null; then ok "thaw: завершился успешно"; else bad "thaw: упал"; fi
n_fsck="$(line_no "e2fsck -p $FDEV")"
n_mount="$(line_no "mount -t ext4 $FDEV $FMOUNT")"
n_prepare="$(line_no "images-import prepare")"
n_cstart="$(line_no "rc-service containerd start")"
n_dstart="$(line_no "rc-service stead-docker start")"
[ -n "$n_fsck" ] && [ -n "$n_mount" ] && [ -n "$n_prepare" ] && [ -n "$n_cstart" ] && [ -n "$n_dstart" ] \
    && [ "$n_fsck" -lt "$n_mount" ] && [ "$n_mount" -lt "$n_prepare" ] \
    && [ "$n_prepare" -lt "$n_cstart" ] && [ "$n_cstart" -lt "$n_dstart" ] \
    && ok "thaw: порядок e2fsck → mount → подключение блобов → containerd → dockerd" \
    || bad "thaw: неверный порядок ($n_fsck/$n_mount/$n_prepare/$n_cstart/$n_dstart)"
[ ! -f "$FSTATE/ready" ] && ok "thaw: файл готовности снят" || bad "thaw: ready остался"
grep -q "stead: thaw: ready" "$FCONSOLE" && ok "thaw: сообщение ready" || bad "thaw: нет сообщения ready"

# 6. Thaw при поломке ФС: e2fsck -p отказ → e2fsck -fy; дальше не идём, если и он отказ.
: >"$FLOG"; : >"$FCONSOLE"
if E2FSCK_RC=4 PATH="$TMP/fbin:$PATH" \
    STEAD_FREEZE_DEV="$FDEV" STEAD_FREEZE_MOUNT="$FMOUNT" \
    STEAD_FREEZE_STATE="$FSTATE" STEAD_FREEZE_LOG="$FLOG" \
    STEAD_FREEZE_CONSOLE="$FCONSOLE" \
    STEAD_FREEZE_IMAGES_SCRIPT="$TMP/fbin/stead-images-import" \
    sh "$FREEZE_SCRIPT" thaw >/dev/null 2>&1; then
    bad "thaw при отказе e2fsck: должен вернуть ошибку"
else
    ok "thaw при отказе e2fsck: вернул ошибку"
fi
grep -qF "e2fsck -p $FDEV" "$FLOG" && grep -qF "e2fsck -fy $FDEV" "$FLOG" \
    && ok "thaw при отказе e2fsck: пробует -fy" || bad "thaw при отказе e2fsck: нет -fy"
grep -q "mount -t\|rc-service .* start" "$FLOG" \
    && bad "thaw при отказе e2fsck: монтирование/старт после ошибки" \
    || ok "thaw при отказе e2fsck: mount/старт не выполняются"

if [ "$fails" -ne 0 ]; then
    printf '%d FAIL\n' "$fails" >&2
    exit 1
fi
printf "все проверки прошли\n"
