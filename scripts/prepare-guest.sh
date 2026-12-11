#!/usr/bin/env bash
# Готовит гостевые артефакты для бандла приложения.
#
# Вход:  dist/guest/vmlinuz и dist/guest/rootfs.tar.zst (их собирает guest/build.sh)
# Выход: App/Resources/vmlinuz и App/Resources/guest.img.zlib
#
# Образ диска создаётся разреженным (4 ГБ логически, ~330 МБ физически) и
# сжимается zlib: приложение распаковывает его при первом запуске.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/dist/guest"
OUT="$ROOT/App/Resources"
DISK_SIZE="${DISK_SIZE:-4G}"

if [ ! -f "$SRC/vmlinuz" ] || [ ! -f "$SRC/rootfs.tar.zst" ]; then
    echo "==> гостевых артефактов нет, собираю"
    "$ROOT/guest/build.sh"
fi

mkdir -p "$OUT"
TMP="$(mktemp -d)"
cleanup() {
    chmod -R u+w "$TMP" 2>/dev/null || true
    rm -rf "$TMP"
}
trap cleanup EXIT

# rootfs и образ лежат рядом, но не друг в друге: mke2fs -d читает каталог,
# и если положить образ внутрь него, получится рекурсия.
ROOTFS="$TMP/rootfs"
IMG="$TMP/guest.img"
mkdir -p "$ROOTFS"

echo "==> распаковываю rootfs"
# Без сохранения владельцев и прав: распаковка идёт от обычного пользователя,
# права внутри образа расставляет mke2fs.
zstd -dc "$SRC/rootfs.tar.zst" \
    | tar -x -C "$ROOTFS" --no-same-owner --no-same-permissions \
        --exclude=./dev --exclude=./proc --exclude=./sys

echo "==> создаю образ $DISK_SIZE"
truncate -s "$DISK_SIZE" "$IMG"
mke2fs -q -t ext4 -d "$ROOTFS" -F "$IMG"

echo "==> проверяю содержимое образа"
debugfs -R "stat /usr/bin/dockerd" "$IMG" 2>/dev/null | grep -q "Type: regular" \
    || { echo "ОШИБКА: в образе нет /usr/bin/dockerd" >&2; exit 1; }

echo "==> сжимаю zlib"
python3 - "$IMG" "$OUT/guest.img.zlib" <<'PY'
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

cp "$SRC/vmlinuz" "$OUT/vmlinuz"

echo "==> готово:"
ls -lh "$OUT"
