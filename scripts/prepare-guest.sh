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
CACHE="${STEAD_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/stead}/guest"
OUT="${GUEST_OUT_DIR:-$ROOT/App/Resources}"
SRC="$ROOT/dist/guest"
DISK_SIZE="${DISK_SIZE:-2G}"
DATA_SIZE="${DATA_SIZE:-16G}"
DATA_SPEC="size=${DATA_SIZE} lazy_itable_init=0 lazy_journal_init=0 metadata_csum=off"
IMAGES_SIZE="${IMAGES_SIZE:-1G}"
IMAGES_SPEC="size=${IMAGES_SIZE} lazy_itable_init=0 lazy_journal_init=0 metadata_csum=off dirs=steady-oci,content,metadata,snapshots"
BUILD_HASH="$(sha256sum "$ROOT/guest/build.sh" | cut -d' ' -f1)"

die() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

stead_cp() { cp -a --reflink=auto "$@" 2>/dev/null || cp -a "$@"; }

# Отметка совпадает с текущими guest/build.sh, guest/init/* и DATA_SPEC.
stamp_matches() {
    local stamp="$1" path name now hash
    [ -f "$stamp" ] || return 1
    [ "$(awk -F': ' '$1 == "build" {print $2; exit}' "$stamp")" = "$BUILD_HASH" ] || return 1
    [ "$(awk -F': ' '$1 == "data" {print $2; exit}' "$stamp")" = "$DATA_SPEC" ] || return 1
    [ "$(awk -F': ' '$1 == "images" {print $2; exit}' "$stamp")" = "$IMAGES_SPEC" ] || return 1
    for path in "$ROOT"/guest/init/*; do
        [ -f "$path" ] || continue
        name="$(basename "$path")"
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
    for f in rootfs.tar.zst vmlinuz initramfs-virt; do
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

make_test_oci() {
    local work="$1" stage="$1.dir"
    # Для проверки на настоящем образе (например, `docker save alpine` / skopeo
    # docker-archive) можно подставить готовый архив: STEAD_TEST_IMAGE=<файл>.
    # Приложение читает и обычный OCI-расклад, и docker-архив.
    if [ -n "${STEAD_TEST_IMAGE:-}" ]; then
        [ -s "$STEAD_TEST_IMAGE" ] || die "нет STEAD_TEST_IMAGE=$STEAD_TEST_IMAGE"
        stead_cp "$STEAD_TEST_IMAGE" "$OUT/.test-oci.tar.tmp.$$"
        mv -f "$OUT/.test-oci.tar.tmp.$$" "$OUT/test-oci.tar"
        return 0
    fi
    rm -rf "$stage"
    mkdir -p "$stage"
    python3 "$ROOT/scripts/make-test-oci.py" build "$CACHE/rootfs.tar.zst" "$stage" >/dev/null \
        || die "не удалось собрать тестовый OCI-образ"
    tar -cf "$OUT/.test-oci.tar.tmp.$$" -C "$stage" oci-layout index.json blobs
    mv -f "$OUT/.test-oci.tar.tmp.$$" "$OUT/test-oci.tar"
    rm -rf "$stage"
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
    make_test_oci "$TMP/test-oci"
    echo "==> гостевой образ готов"
    exit 0
fi

if [ "${FORCE:-0}" = "1" ] || ! cache_sources_ready; then
    echo "==> собираю исходники гостя (Alpine, aarch64)"
    FORCE=1 "$ROOT/guest/build.sh"
    for f in rootfs.tar.zst vmlinuz initramfs-virt; do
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

ALPINE_RELEASE="$(tr -d '[:space:]' < "$ROOTFS/etc/alpine-release" 2>/dev/null || true)"
[ -n "$ALPINE_RELEASE" ] || die "в rootfs нет /etc/alpine-release"

install -m 0644 "$ROOT/guest/init/interfaces" "$ROOTFS/etc/network/interfaces"
install -m 0644 "$ROOT/guest/init/hostname" "$ROOTFS/etc/hostname"
# Штатный docker в runlevel не ставим: dockerd поднимает stead-docker.
rm -f "$ROOTFS/etc/runlevels/default/docker" "$ROOTFS/etc/runlevels/boot/docker"
install -m 0755 "$ROOT/guest/init/dev" "$ROOTFS/etc/init.d/dev"
for service in stead-images stead-data stead-docker stead-api stead-sync; do
    install -m 0755 "$ROOT/guest/init/$service" "$ROOTFS/etc/init.d/$service"
done
install -m 0755 "$ROOT/guest/init/stead-sync-handler" "$ROOTFS/usr/local/bin/stead-sync-handler"
install -m 0755 "$ROOT/guest/init/stead-freeze" "$ROOTFS/usr/local/bin/stead-freeze"
install -m 0755 "$ROOT/guest/init/stead-snapshots" "$ROOTFS/usr/local/bin/stead-snapshots"
install -m 0755 "$ROOT/guest/init/stead-images-import" "$ROOTFS/usr/local/bin/stead-images-import"
mkdir -p "$ROOTFS/etc/runlevels/default"
for service in stead-images stead-data stead-docker stead-api stead-sync; do
    ln -sfn "/etc/init.d/$service" "$ROOTFS/etc/runlevels/default/$service"
done
# Корень containerd — отдельный диск образов (/dev/vdc), не симлинк.
rm -rf "$ROOTFS/var/lib/containerd"
mkdir -p "$ROOTFS/var/lib/containerd"

printf '==> собираю системный образ %s\n' "$DISK_SIZE"
truncate -s "$DISK_SIZE" "$SYSTEM_IMG"
mke2fs -q -t ext4 -d "$ROOTFS" -F "$SYSTEM_IMG"

has_file() {
    debugfs -R "stat $2" "$1" 2>/dev/null | grep -q "$3"
}

has_file "$SYSTEM_IMG" /usr/bin/dockerd "Type: regular" || die "в образе нет /usr/bin/dockerd"
has_file "$SYSTEM_IMG" /usr/local/bin/stead-sync-handler "Type: regular" \
    || die "в образе нет stead-sync-handler"
for service in dev stead-images stead-data stead-docker stead-api stead-sync; do
    has_file "$SYSTEM_IMG" "/etc/init.d/$service" "Type: regular" \
        || die "в образе нет /etc/init.d/$service"
done
for tool in stead-sync-handler stead-freeze stead-snapshots stead-images-import; do
    has_file "$SYSTEM_IMG" "/usr/local/bin/$tool" "Type: regular" \
        || die "в образе нет /usr/local/bin/$tool"
done
has_file "$SYSTEM_IMG" /usr/bin/ctr "Type: regular" || die "в образе нет /usr/bin/ctr"
for service in stead-images stead-data stead-docker stead-api stead-sync; do
    has_file "$SYSTEM_IMG" "/etc/runlevels/default/$service" "Type: symlink" \
        || die "$service не в runlevel default"
done
for legacy in stead-lockdown stead-status stead-control stead-agent; do
    if debugfs -R "stat /etc/init.d/$legacy" "$SYSTEM_IMG" 2>/dev/null | grep -q "Type:"; then
        die "в образе осталась служба $legacy"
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
e2fsck -fn "$DATA_IMG" >/dev/null
python3 "$ROOT/scripts/pack-sparse.py" \
    "$DATA_IMG" "$TMP_OUT/data.img.zlib" "$TMP_OUT/data.img.map.json"

printf '==> собираю диск образов %s\n' "$IMAGES_SIZE"
truncate -s "$IMAGES_SIZE" "$IMAGES_IMG"
mke2fs -q -t ext4 -O ^metadata_csum -E lazy_itable_init=0,lazy_journal_init=0 -F "$IMAGES_IMG"
for dir in \
    /steady-oci \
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
    echo "alpine: $ALPINE_RELEASE"
    echo "data: $DATA_SPEC"
    echo "images: $IMAGES_SPEC"
    echo "build: $BUILD_HASH"
    for script in "$ROOT"/guest/init/*; do
        [ -f "$script" ] || continue
        printf '%s %s\n' "$(sha256sum "$script" | cut -d' ' -f1)" "$(basename "$script")"
    done
} > "$TMP_OUT/guest.img.stamp"

make_test_oci "$TMP/test-oci"

for name in $ARTIFACTS; do
    cache_put "$TMP_OUT/$name" "$name"
done
for name in $ARTIFACTS; do
    mv -f "$TMP_OUT/$name" "$OUT/$name"
done
# Отметка времени — после установки: свежий checkout не должен выглядеть
# новее образа.
touch "$OUT/guest.img.zlib" "$OUT/guest.img.stamp"

printf '==> гостевой образ готов (Alpine %s)\n' "$ALPINE_RELEASE"
