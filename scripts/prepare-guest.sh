#!/usr/bin/env bash
# Готовит гостевые артефакты для бандла: ядро, initramfs, сжатый системный
# образ Alpine с dockerd и разреженный диск данных.
#
# Источник: guest/build.sh (rootfs.tar.zst, vmlinuz, initramfs-virt). Службы
# гостя лежат в guest/init и устанавливаются сюда же в распакованный rootfs.
# Готовое хранится в кэше сборки; образ пересобирается, если изменился
# guest/build.sh, какой-либо файл guest/init или спецификация диска данных.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
"$ROOT/scripts/gen-config.sh"
. "$ROOT/guest/init/stead.conf"
CACHE="${STEAD_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/stead}/guest"
OUT="${GUEST_OUT_DIR:-$ROOT/App/Resources}"
SRC="$ROOT/dist/guest"
DISK_SIZE="${DISK_SIZE:-2G}"
DATA_SIZE="${DATA_SIZE:-16G}"
DATA_SPEC="size=${DATA_SIZE} lazy_itable_init=0 lazy_journal_init=0 metadata_csum=off"
IMAGES_SIZE="${IMAGES_SIZE:-16G}"
IMAGES_SPEC="size=${IMAGES_SIZE} lazy_itable_init=0 lazy_journal_init=0 metadata_csum=off dirs=content,metadata,snapshots"
BUILD_HASH="$(
    {
        sha256sum "$ROOT/guest/build.sh"
        find "$ROOT/guest/init" "$ROOT/guest/agent" -type f 2>/dev/null |
            LC_ALL=C sort | xargs -r sha256sum
    } | sha256sum | cut -d' ' -f1
)"
GUEST_SOURCES=("$ROOT"/guest/init/* "$ROOT"/guest/agent/*)

die() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

stead_cp() { cp -a --reflink=auto "$@" 2>/dev/null || cp -a "$@"; }

# Отметка совпадает с текущими guest/build.sh, guest/init/*, guest/agent/* и
# спецификациями дисков.
stamp_matches() {
    local stamp="$1" path name now hash
    [ -f "$stamp" ] || return 1
    [ "$(awk -F': ' '$1 == "build" {print $2; exit}' "$stamp")" = "$BUILD_HASH" ] || return 1
    [ "$(awk -F': ' '$1 == "data" {print $2; exit}' "$stamp")" = "$DATA_SPEC" ] || return 1
    [ "$(awk -F': ' '$1 == "images" {print $2; exit}' "$stamp")" = "$IMAGES_SPEC" ] || return 1
    for path in "${GUEST_SOURCES[@]}"; do
        [ -f "$path" ] || continue
        name="${path#"$ROOT"/guest/}"
        now="$(sha256sum "$path" | cut -d' ' -f1)"
        hash="$(awk -v n="$name" '$2 == n {print $1}' "$stamp" | head -1)"
        [ "$hash" = "$now" ] || return 1
    done
    return 0
}

cache_guest_ready() {
    local f
    for f in vmlinuz initramfs-virt guest.img.zlib data.img.zlib data.img.map.json images.img.zlib images.img.map.json; do
        [ -s "$CACHE/$f" ] || return 1
    done
    stamp_matches "$CACHE/guest.img.stamp"
}

cache_sources_ready() {
    local f
    for f in rootfs.tar.zst vmlinuz initramfs-virt "$STEAD_AGENT_BINARY"; do
        [ -s "$CACHE/$f" ] || return 1
    done
    [ "$(cat "$CACHE/rootfs.stamp" 2>/dev/null || true)" = "$BUILD_HASH" ]
}

cache_put() {
    local src="$1" name="$2"
    mkdir -p "$CACHE"
    stead_cp "$src" "$CACHE/.$name.tmp.$$"
    mv -f "$CACHE/.$name.tmp.$$" "$CACHE/$name"
}

mkdir -p "$OUT"
TMP="$(mktemp -d)"
trap 'chmod -R u+w "$TMP" 2>/dev/null || true; rm -rf "$TMP"' EXIT

ROOTFS="$TMP/rootfs"
SYSTEM_IMG="$TMP/guest.img"
DATA_IMG="$TMP/data.img"
IMAGES_IMG="$TMP/images.img"
TMP_OUT="$TMP/out"
mkdir -p "$ROOTFS" "$TMP_OUT"
ARTIFACTS="guest.img.zlib guest.img.stamp data.img.zlib data.img.map.json images.img.zlib images.img.map.json vmlinuz initramfs-virt"

if [ "${FORCE:-0}" != "1" ] && cache_guest_ready; then
    for name in $ARTIFACTS; do
        stead_cp "$CACHE/$name" "$TMP_OUT/$name"
    done
    for name in $ARTIFACTS; do
        mv -f "$TMP_OUT/$name" "$OUT/$name"
    done
    touch "$OUT/guest.img.zlib" "$OUT/guest.img.stamp"
    echo "==> гостевой образ готов"
    exit 0
fi

if [ "${FORCE:-0}" = "1" ] || ! cache_sources_ready; then
    echo "==> собираю исходники минимального гостя (без Alpine/dockerd, aarch64)"
    FORCE=1 "$ROOT/guest/build.sh"
    for f in rootfs.tar.zst vmlinuz initramfs-virt "$STEAD_AGENT_BINARY"; do
        [ -s "$SRC/$f" ] || die "guest/build.sh не дал $SRC/$f"
        cache_put "$SRC/$f" "$f"
    done
    printf '%s\n' "$BUILD_HASH" > "$CACHE/rootfs.stamp"
fi

echo "==> распаковываю rootfs"
zstd -dc --long=31 "$CACHE/rootfs.tar.zst" \
    | tar -x -C "$ROOTFS" --no-same-owner --no-same-permissions \
        --exclude=./dev --exclude=./proc --exclude=./sys
chmod u+w "$ROOTFS"
mkdir -p "$ROOTFS/dev" "$ROOTFS/proc" "$ROOTFS/sys"

# Гость — arm64: проверяем ELF-заголовок busybox (e_machine=183).
machine="$(od -An -tu2 -j18 -N2 "$ROOTFS/bin/busybox" | tr -d ' ')"
[ "$machine" = "183" ] || die "rootfs не aarch64 (e_machine=$machine)"

GUEST_RELEASE="$(tr -d '[:space:]' < "$ROOTFS/etc/stead-release" 2>/dev/null || true)"
[ "$GUEST_RELEASE" = "minimal-linux" ] || die "в rootfs нет /etc/stead-release=minimal-linux"
if [ -e "$ROOTFS/etc/alpine-release" ] || [ -e "$ROOTFS/usr/bin/dockerd" ] ||
   [ -e "$ROOTFS/sbin/openrc" ] || [ -e "$ROOTFS/etc/init.d" ]; then
    die "в rootfs остались Alpine/OpenRC/dockerd"
fi
# Корень containerd — отдельный диск образов (/dev/vdc), не симлинк.
rm -rf "$ROOTFS$STEAD_CONTAINERD_DIR"
mkdir -p "$ROOTFS$STEAD_CONTAINERD_DIR"

printf '==> собираю системный образ %s\n' "$DISK_SIZE"
truncate -s "$DISK_SIZE" "$SYSTEM_IMG"
mke2fs -q -t ext4 -d "$ROOTFS" -F "$SYSTEM_IMG"

has_file() {
    debugfs -R "stat $2" "$1" 2>/dev/null | grep -q "$3"
}

has_file "$SYSTEM_IMG" /sbin/init "Type: regular" || die "в образе нет /sbin/init"
has_file "$SYSTEM_IMG" "/usr/local/bin/$STEAD_AGENT_BINARY" "Type: regular" \
    || die "в образе нет $STEAD_AGENT_BINARY"
has_file "$SYSTEM_IMG" /usr/bin/containerd "Type: regular" \
    || die "в образе нет containerd"
has_file "$SYSTEM_IMG" /usr/bin/containerd-shim-runc-v2 "Type: regular" \
    || die "в образе нет containerd-shim-runc-v2"
has_file "$SYSTEM_IMG" /usr/bin/runc "Type: regular" || die "в образе нет runc"
has_file "$SYSTEM_IMG" /etc/containerd/config.toml "Type: regular" \
    || die "в образе нет /etc/containerd/config.toml"
for forbidden in /usr/bin/dockerd /sbin/openrc /etc/alpine-release /usr/bin/apk /etc/init.d; do
    if debugfs -R "stat $forbidden" "$SYSTEM_IMG" 2>/dev/null | grep -q "Type:"; then
        die "в минимальном образе остался $forbidden"
    fi
done

python3 - "$SYSTEM_IMG" "$TMP_OUT/guest.img.zlib" <<'PY'
import sys, zlib
source, target = sys.argv[1], sys.argv[2]
with open(source, "rb") as src, open(target, "wb") as dst:
    compressor = zlib.compressobj(9)
    while True:
        chunk = src.read(4 << 20)
        if not chunk:
            break
        dst.write(compressor.compress(chunk))
    dst.write(compressor.flush())
PY

printf '==> собираю диск данных %s\n' "$DATA_SIZE"
truncate -s "$DATA_SIZE" "$DATA_IMG"
mke2fs -q -t ext4 -O ^metadata_csum -E lazy_itable_init=0,lazy_journal_init=0 -F "$DATA_IMG"
printf '%s\n' "$STEAD_FSCK_EPOCH" >"$TMP/fsck-epoch"
debugfs -w -R "write $TMP/fsck-epoch /.fsck-epoch" "$DATA_IMG" >/dev/null 2>&1 \
    || die "не удалось записать эпоху e2fsck в data.img"
e2fsck -fn "$DATA_IMG" >/dev/null
python3 "$ROOT/scripts/pack-sparse.py" \
    "$DATA_IMG" "$TMP_OUT/data.img.zlib" "$TMP_OUT/data.img.map.json"

printf '==> собираю диск образов %s\n' "$IMAGES_SIZE"
truncate -s "$IMAGES_SIZE" "$IMAGES_IMG"
mke2fs -q -t ext4 -O ^metadata_csum -E lazy_itable_init=0,lazy_journal_init=0 -F "$IMAGES_IMG"
for dir in \
    /io.containerd.content.v1.content \
    /io.containerd.content.v1.content/blobs \
    /io.containerd.content.v1.content/blobs/sha256 \
    /io.containerd.content.v1.content/ingest \
    /io.containerd.metadata.v1.bolt \
    /io.containerd.snapshotter.v1.overlayfs \
    /io.containerd.snapshotter.v1.overlayfs/snapshots; do
    debugfs -w -R "mkdir $dir" "$IMAGES_IMG" >/dev/null 2>&1 || die "не удалось создать $dir в images.img"
done
e2fsck -fn "$IMAGES_IMG" >/dev/null || die "e2fsck images.img не прошёл"
python3 "$ROOT/scripts/pack-sparse.py" \
    "$IMAGES_IMG" "$TMP_OUT/images.img.zlib" "$TMP_OUT/images.img.map.json"

cp "$CACHE/vmlinuz" "$TMP_OUT/vmlinuz"
install -m 0644 "$CACHE/initramfs-virt" "$TMP_OUT/initramfs-virt"
zcat "$TMP_OUT/initramfs-virt" | grep -ac 'virtio_blk' >/dev/null \
    || die "в initramfs нет virtio_blk"
zcat "$TMP_OUT/initramfs-virt" | grep -ac 'ext4' >/dev/null \
    || die "в initramfs нет ext4"

{
    echo "собрано: $(date -Iseconds)"
    echo "guest: $GUEST_RELEASE"
    echo "data: $DATA_SPEC"
    echo "images: $IMAGES_SPEC"
    echo "build: $BUILD_HASH"
    for script in "${GUEST_SOURCES[@]}"; do
        [ -f "$script" ] || continue
        printf '%s %s\n' "$(sha256sum "$script" | cut -d' ' -f1)" "${script#"$ROOT"/guest/}"
    done
} > "$TMP_OUT/guest.img.stamp"

for name in $ARTIFACTS; do
    cache_put "$TMP_OUT/$name" "$name"
done
for name in $ARTIFACTS; do
    mv -f "$TMP_OUT/$name" "$OUT/$name"
done
# Отметка времени — после установки: свежий checkout не должен выглядеть
# новее образа.
touch "$OUT/guest.img.zlib" "$OUT/guest.img.stamp"

printf '==> гостевой образ готов (минимальный Linux, без Alpine/dockerd)\n'
