#!/usr/bin/env bash
# Готовит гостевые артефакты для бандла приложения.
#
# Вход:  dist/guest/vmlinuz и dist/guest/rootfs.tar.zst (их собирает guest/build.sh)
# Выход: App/Resources/vmlinuz, guest.img.zlib, data.img.zlib, data.img.map.json
#
# Системный образ (guest.img) — Alpine + dockerd, 2 ГБ, сжатый zlib.
# Диск данных (data.img) — пустая ext4 на 64 ГБ: в бандл идут только занятые
# участки (карта + поток), приложение разворачивает их в разреженный файл.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/dist/guest"
OUT="$ROOT/App/Resources"
DISK_SIZE="${DISK_SIZE:-2G}"
DATA_SIZE="${DATA_SIZE:-64G}"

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

ROOTFS="$TMP/rootfs"
SYSTEM_IMG="$TMP/guest.img"
DATA_IMG="$TMP/data.img"
mkdir -p "$ROOTFS"

echo "==> распаковываю rootfs"
zstd -dc "$SRC/rootfs.tar.zst" \
    | tar -x -C "$ROOTFS" --no-same-owner --no-same-permissions \
        --exclude=./dev --exclude=./proc --exclude=./sys

echo "==> добавляю init-скрипты"
# Скрипты лежат в репозитории, а не внутри контейнерной сборки: так их можно
# менять и проверять без пересборки rootfs.
install -m 0755 "$ROOT/guest/init/stead-data" "$ROOTFS/etc/init.d/stead-data"
install -m 0755 "$ROOT/guest/init/stead-lockdown" "$ROOTFS/etc/init.d/stead-lockdown"
mkdir -p "$ROOTFS/etc/runlevels/default"
ln -sfn /etc/init.d/stead-data "$ROOTFS/etc/runlevels/default/stead-data"
ln -sfn /etc/init.d/stead-lockdown "$ROOTFS/etc/runlevels/default/stead-lockdown"

echo "==> создаю системный образ $DISK_SIZE"
truncate -s "$DISK_SIZE" "$SYSTEM_IMG"
mke2fs -q -t ext4 -d "$ROOTFS" -F "$SYSTEM_IMG"

echo "==> проверяю системный образ"
debugfs -R "stat /usr/bin/dockerd" "$SYSTEM_IMG" 2>/dev/null | grep -q "Type: regular" \
    || { echo "ОШИБКА: в образе нет /usr/bin/dockerd" >&2; exit 1; }
debugfs -R "stat /etc/init.d/stead-data" "$SYSTEM_IMG" 2>/dev/null | grep -q "Type: regular" \
    || { echo "ОШИБКА: в образе нет stead-data" >&2; exit 1; }

echo "==> сжимаю системный образ"
python3 - "$SYSTEM_IMG" "$OUT/guest.img.zlib" <<'PY'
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

echo "==> создаю диск данных $DATA_SIZE и упаковываю занятые участки"
truncate -s "$DATA_SIZE" "$DATA_IMG"
mke2fs -q -t ext4 -F "$DATA_IMG"
python3 "$ROOT/scripts/pack-sparse.py" \
    "$DATA_IMG" "$OUT/data.img.zlib" "$OUT/data.img.map.json"

cp "$SRC/vmlinuz" "$OUT/vmlinuz"

echo "==> готово:"
ls -lh "$OUT"
