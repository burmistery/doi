#!/usr/bin/env bash
# Готовит гостевые артефакты для бандла приложения.
#
# Вход:  dist/guest/vmlinuz, initramfs-virt, rootfs.tar.zst (их собирает
#        guest/build.sh, если их нет; иначе берутся из кэша)
# Выход: App/Resources/vmlinuz, initramfs-virt, guest.img.zlib, guest.img.stamp,
#        data.img.zlib, data.img.map.json — и то же самое в кэше
#        ~/.cache/stead/guest (scripts/cache-env.sh).
#
# Системный образ (guest.img) — Alpine + dockerd, 2 ГБ, сжатый zlib.
# Диск данных (data.img) — пустая ext4 на 16 ГБ, созданная без lazy init
# (`lazy_itable_init=0,lazy_journal_init=0`): меньше групп и никакого фонового
# ext4lazyinit при монтировании. В бандл идут только занятые участки (карта +
# поток), приложение разворачивает их в разреженный файл.
#
# Кэш вне репозитория — единственный источник готовых артефактов: чистка
# рабочего дерева его не задевает, а сборка из чужого worktree не зависит от
# «эталонной копии» в основном дереве владельца. Если в кэше всё есть и
# отметка совпадает с текущими guest/init — образ не пересобирается, файлы
# просто копируются в App/Resources. FORCE=1 пересобирает rootfs и образ заново.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
"$ROOT/scripts/guard-main-build.sh"
# shellcheck source=scripts/cache-env.sh
source "$ROOT/scripts/cache-env.sh"
SRC="${GUEST_ARTIFACTS_DIR:-$ROOT/dist/guest}"
OUT="${GUEST_OUT_DIR:-$ROOT/App/Resources}"
CACHE_SRC="$STEAD_CACHE_GUEST"
DISK_SIZE="${DISK_SIZE:-2G}"
DATA_SIZE="${DATA_SIZE:-16G}"
# Спецификация диска данных: входит в отметку сборки, чтобы смена размера или
# флагов mkfs пересобрала data.img даже при тёплом кэше (иначе из кэша
# подставлялся старый образ с lazy init и большим размером).
DATA_SPEC="size=${DATA_SIZE} lazy_itable_init=0 lazy_journal_init=0 metadata_csum=off"

# Отметка сборки совпадает с текущими guest/init <и спецификацией data.img>:
# какие init-скрипты вошли в образ и как собран диск данных — видно по sha256
# и строке data в guest.img.stamp (её пишет этот же скрипт).
stamp_matches_init() {
    local stamp="$1" path name now hash stored_spec
    [ -f "$stamp" ] || return 1
    stored_spec="$(awk -F': ' '$1 == "data" {print $2; exit}' "$stamp")"
    [ "$stored_spec" = "$DATA_SPEC" ] || return 1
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
    for f in vmlinuz initramfs-virt guest.img.zlib data.img.zlib data.img.map.json; do
        [ -s "$CACHE_SRC/$f" ] || return 1
    done
    stamp_matches_init "$CACHE_SRC/guest.img.stamp"
}

cache_sources_ready() {
    local f
    for f in rootfs.tar.zst vmlinuz initramfs-virt; do
        [ -s "$CACHE_SRC/$f" ] || return 1
    done
    return 0
}

# Атомарная запись в кэш: недописанный файл не должен выглядеть готовым.
cache_put() {
    local src="$1" name="$2"
    mkdir -p "$CACHE_SRC"
    stead_cp "$src" "$CACHE_SRC/.$name.tmp.$$"
    mv -f "$CACHE_SRC/.$name.tmp.$$" "$CACHE_SRC/$name"
}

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
# Готовые файлы пишем в TMP и переносим в OUT целиком: в рабочем дереве
# App/Resources может быть жёсткой ссылкой на кэш или копию владельца, и
# запись в существующий файл испортила бы её. Замена через mv разрывает ссылку.
TMP_OUT="$TMP/out"
mkdir -p "$ROOTFS" "$TMP_OUT"

# Та же проверка, что в CI: образ обязан быть собран из guest/init (dev,
# runlevel, порядок containerd→dockerd). Иначе сборка падает здесь, а не на
# телефоне после установки. Проверяются и собранный образ, и взятый из кэша.
verify_guest_image() {
    local image="$1"
    local verify="${STEAD_VERIFY_GUEST:-$ROOT/scripts/verify-guest-image.py}"
    [ -n "$verify" ] || return 0
    [ "$verify" != "true" ] || return 0
    if ! python3 "$verify" --root "$ROOT" "$image"; then
        echo "ОШИБКА: образ гостя не прошёл проверку (dev / runlevel / dockerd) — сборка остановлена" >&2
        exit 1
    fi
}

# Готовый образ в кэше и он из текущих guest/init — пересобирать нечего.
# Копируем в TMP_OUT, проверяем распаковкой и только потом кладём в OUT:
# подменённый старый образ не должен попасть в App/Resources и в бандл.
if [ "${FORCE:-0}" != "1" ] && cache_guest_ready; then
    echo "==> гостевые артефакты беру из кэша $CACHE_SRC"
    for name in guest.img.zlib guest.img.stamp data.img.zlib data.img.map.json vmlinuz initramfs-virt; do
        stead_cp "$CACHE_SRC/$name" "$TMP_OUT/$name"
    done
    verify_guest_image "$TMP_OUT/guest.img.zlib"
    for name in guest.img.zlib guest.img.stamp data.img.zlib data.img.map.json vmlinuz initramfs-virt; do
        mv -f "$TMP_OUT/$name" "$OUT/$name"
    done
    # Отметка времени образа — после установки: свежая рабочая копия
    # (guest/init из checkout) не должна выглядеть «новее образа».
    touch "$OUT/guest.img.zlib" "$OUT/guest.img.stamp"
    echo "==> готово (из кэша):"
    ls -lh "$OUT" "$OUT/guest.img.stamp"
    exit 0
fi

# Исходники образа (rootfs, ядро, initramfs) тоже в кэше: пересборка при
# смене guest/init не должна каждый раз ходить в сеть и гонять Alpine под
# эмуляцией.
sources_ready=1
for f in rootfs.tar.zst vmlinuz initramfs-virt; do
    [ -f "$SRC/$f" ] || sources_ready=0
done
if [ "${FORCE:-0}" = "1" ] || [ "$sources_ready" = 0 ]; then
    if [ "${FORCE:-0}" != "1" ] && cache_sources_ready; then
        echo "==> исходники гостя беру из кэша $CACHE_SRC"
        mkdir -p "$SRC"
        for f in rootfs.tar.zst vmlinuz initramfs-virt; do
            [ -e "$SRC/$f" ] && continue
            stead_cp "$CACHE_SRC/$f" "$SRC/$f"
        done
    else
        echo "==> гостевых артефактов нет, собираю"
        FORCE="${FORCE:-0}" "$ROOT/guest/build.sh"
        for f in rootfs.tar.zst vmlinuz initramfs-virt; do
            [ -f "$SRC/$f" ] && cache_put "$SRC/$f" "$f"
        done
    fi
fi
for f in rootfs.tar.zst vmlinuz initramfs-virt; do
    [ -f "$SRC/$f" ] || { echo "ОШИБКА: нет исходника гостя $SRC/$f (guest/build.sh не дал его)" >&2; exit 1; }
done

echo "==> распаковываю rootfs"
zstd -dc "$SRC/rootfs.tar.zst" \
    | tar -x -C "$ROOTFS" --no-same-owner --no-same-permissions \
        --exclude=./dev --exclude=./proc --exclude=./sys

# Точки монтирования в tar не попадают (исключены выше), а без них
# initramfs не может смонтировать /proc, /sys и /dev на корень только для чтения.
# Сам каталог rootfs распакован с правами 0555, поэтому сначала возвращаем запись.
chmod u+w "$ROOTFS"
mkdir -p "$ROOTFS/dev" "$ROOTFS/proc" "$ROOTFS/sys"

# Гость — arm64. x86-rootfs на aarch64-ядре даёт «Exec format error» на
# /sbin/init, поэтому архитектуру проверяем по ELF-заголовку (e_machine=183).
machine="$(od -An -tu2 -j18 -N2 "$ROOTFS/bin/busybox" | tr -d ' ')"
if [ "$machine" != "183" ]; then
    echo "ОШИБКА: rootfs не aarch64 (e_machine=$machine); собери образ с GUEST_ARCH=arm64" >&2
    exit 1
fi

# Версия Alpine из самого образа: попадает в отметку и в build-info.json,
# чтобы экран «О программе» показывал её без запуска ВМ.
ALPINE_RELEASE="$(tr -d '[:space:]' < "$ROOTFS/etc/alpine-release" 2>/dev/null || true)"
[ -n "$ALPINE_RELEASE" ] || { echo "ОШИБКА: в rootfs нет /etc/alpine-release" >&2; exit 1; }
echo "==> версия Alpine в образе: $ALPINE_RELEASE"

echo "==> добавляю init-скрипты"
# Скрипты лежат в репозитории, а не внутри контейнерной сборки: так их можно
# менять и проверять без пересборки rootfs.
install -m 0644 "$ROOT/guest/init/interfaces" "$ROOTFS/etc/network/interfaces"
install -m 0644 "$ROOT/guest/init/hostname" "$ROOTFS/etc/hostname"
install -m 0755 "$ROOT/guest/init/stead-data" "$ROOTFS/etc/init.d/stead-data"
install -m 0755 "$ROOT/guest/init/stead-lockdown" "$ROOTFS/etc/init.d/stead-lockdown"
install -m 0755 "$ROOT/guest/init/stead-docker" "$ROOTFS/etc/init.d/stead-docker"
install -m 0755 "$ROOT/guest/init/stead-status" "$ROOTFS/etc/init.d/stead-status"
install -m 0755 "$ROOT/guest/init/stead-control" "$ROOTFS/etc/init.d/stead-control"
install -m 0755 "$ROOT/guest/init/stead-images" "$ROOTFS/etc/init.d/stead-images"
# Точка монтирования ro-диска образов должна быть в образе: иначе `mkdir -p /mnt/steadimg`
# в госте создаёт каталог на корне (rw до lockdown) и меняет sha256 guest.img —
# падает проверка immutable root даже без ro-диска образов.
mkdir -p "$ROOTFS/mnt/steadimg"
mkdir -p "$ROOTFS/usr/local/bin"
install -m 0755 "$ROOT/guest/init/stead-control-handler" "$ROOTFS/usr/local/bin/stead-control-handler"
install -m 0755 "$ROOT/guest/init/stead-images-import" "$ROOTFS/usr/local/bin/stead-images-import"
install -m 0755 "$ROOT/guest/init/stead-snapshots" "$ROOTFS/usr/local/bin/stead-snapshots"
install -m 0755 "$ROOT/guest/init/stead-freeze" "$ROOTFS/usr/local/bin/stead-freeze"
# Состояние containerd — на диске данных (/var/lib/docker, vdb), а корень
# монтируется только для чтения: в образе /var/lib/containerd — симлинк.
rm -rf "$ROOTFS/var/lib/containerd"
ln -sfn /var/lib/docker/containerd "$ROOTFS/var/lib/containerd"
# Штатные скрипты openrc 0.64 `hwdrivers` и `machine-id` объявляют `need dev`,
# а `dev` в этом образе никто не предоставляет: `devfs` даёт только
# `dev-mount`. Без службы `dev` openrc на каждом старте пишет
# «Service 'hwdrivers' needs non existent service 'dev'». Служба в runlevel не
# входит, поэтому порядок и время загрузки не меняются.
install -m 0755 "$ROOT/guest/init/dev" "$ROOTFS/etc/init.d/dev"
mkdir -p "$ROOTFS/etc/runlevels/default"
ln -sfn /etc/init.d/stead-data "$ROOTFS/etc/runlevels/default/stead-data"
ln -sfn /etc/init.d/stead-lockdown "$ROOTFS/etc/runlevels/default/stead-lockdown"
ln -sfn /etc/init.d/stead-docker "$ROOTFS/etc/runlevels/default/stead-docker"
ln -sfn /etc/init.d/stead-status "$ROOTFS/etc/runlevels/default/stead-status"
ln -sfn /etc/init.d/stead-control "$ROOTFS/etc/runlevels/default/stead-control"
ln -sfn /etc/init.d/stead-images "$ROOTFS/etc/runlevels/default/stead-images"
# Штатный сервис docker не должен стартовать параллельно со stead-docker.
rm -f "$ROOTFS/etc/runlevels/default/docker" "$ROOTFS/etc/runlevels/boot/docker"

echo "==> создаю системный образ $DISK_SIZE"
truncate -s "$DISK_SIZE" "$SYSTEM_IMG"
mke2fs -q -t ext4 -d "$ROOTFS" -F "$SYSTEM_IMG"

echo "==> проверяю системный образ"
debugfs -R "stat /usr/bin/dockerd" "$SYSTEM_IMG" 2>/dev/null | grep -q "Type: regular" \
    || { echo "ОШИБКА: в образе нет /usr/bin/dockerd" >&2; exit 1; }
debugfs -R "stat /etc/init.d/stead-data" "$SYSTEM_IMG" 2>/dev/null | grep -q "Type: regular" \
    || { echo "ОШИБКА: в образе нет stead-data" >&2; exit 1; }
# Службы из `guest/init` проверяем поимённо: образ пересобирается не каждый раз,
# и однажды в бандл уже уехал rootfs без `/etc/init.d/dev` — гость писал
# «Service 'hwdrivers' needs non existent service 'dev'», а причина была не в
# openrc, а в том, что фикс не дошёл до образа (запуск #118, 14.12).
for init in dev stead-docker stead-status stead-control; do
    debugfs -R "stat /etc/init.d/$init" "$SYSTEM_IMG" 2>/dev/null | grep -q "Type: regular" \
        || { echo "ОШИБКА: в образе нет /etc/init.d/$init (смотри guest/init и этот скрипт)" >&2; exit 1; }
done
# Ссылка в runlevel: без неё openrc службу не запустит, и dockerd не поднимется.
debugfs -R "stat /etc/runlevels/default/stead-docker" "$SYSTEM_IMG" 2>/dev/null | grep -q "Type: symlink" \
    || { echo "ОШИБКА: stead-docker не в runlevel default" >&2; exit 1; }

echo "==> сжимаю системный образ"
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
# Та же проверка, что в CI: образ обязан быть собран из guest/init (dev,
# runlevel, порядок containerd→dockerd). Иначе сборка падает здесь, а не на
# телефоне после установки.
verify_guest_image "$TMP_OUT/guest.img.zlib"

echo "==> создаю диск данных $DATA_SIZE без lazy init и упаковываю занятые участки"
truncate -s "$DATA_SIZE" "$DATA_IMG"
mke2fs -q -t ext4 -O ^metadata_csum -E lazy_itable_init=0,lazy_journal_init=0 -F "$DATA_IMG"
# Свежий образ обязан быть чистым: иначе e2fsck в госте (и тест) увидят мусор.
e2fsck -fn "$DATA_IMG" >/dev/null
python3 "$ROOT/scripts/pack-sparse.py" \
    "$DATA_IMG" "$TMP_OUT/data.img.zlib" "$TMP_OUT/data.img.map.json"

cp "$SRC/vmlinuz" "$TMP_OUT/vmlinuz"

echo "==> копирую initramfs"
# Ядро linux-virt держит virtio_blk и ext4 модулями: без initramfs гость не
# видит дисков вообще. Проверяем, что нужные модули действительно внутри.
install -m 0644 "$SRC/initramfs-virt" "$TMP_OUT/initramfs-virt"
# grep без -q: с pipefail ранний выход по -q закрывает трубу zcat (SIGPIPE)
# и проверка падает на ровном месте.
zcat "$TMP_OUT/initramfs-virt" | grep -ac 'virtio_blk' >/dev/null \
    || { echo "ОШИБКА: в initramfs нет virtio_blk" >&2; exit 1; }
zcat "$TMP_OUT/initramfs-virt" | grep -ac 'ext4' >/dev/null \
    || { echo "ОШИБКА: в initramfs нет ext4" >&2; exit 1; }

# Отметка сборки: какие init-скрипты вошли в образ и когда он собран.
# По ней видно, что образ не старше исходников: однажды в бандл уехал rootfs
# без `guest/init/dev` (фикс был, а образа из него не собрали), и гость писал
# «Service 'hwdrivers' needs non existent service 'dev'» (запуск #118, 14.12).
{
    echo "собрано: $(date -Iseconds)"
    echo "alpine: $ALPINE_RELEASE"
    echo "data: $DATA_SPEC"
    for script in "$ROOT"/guest/init/*; do
        [ -f "$script" ] || continue
        printf '%s %s\n' "$(sha256sum "$script" | cut -d' ' -f1)" "$(basename "$script")"
    done
} >"$TMP_OUT/guest.img.stamp"

# Сначала кладём готовое в кэш (атомарно), потом в рабочее дерево: если
# сборка прервётся, кэш не останется с недописанным образом.
echo "==> сохраняю в кэш $CACHE_SRC"
for name in guest.img.zlib guest.img.stamp data.img.zlib data.img.map.json vmlinuz initramfs-virt; do
    cache_put "$TMP_OUT/$name" "$name"
done

echo "==> устанавливаю артефакты в $OUT"
for name in guest.img.zlib guest.img.stamp data.img.zlib data.img.map.json vmlinuz initramfs-virt; do
    mv -f "$TMP_OUT/$name" "$OUT/$name"
done
# Отметка времени образа — после исходников: свежий checkout (guest/init с
# временем текущего момента) не должен каждый раз считаться «новее образа».
touch "$OUT/guest.img.zlib" "$OUT/guest.img.stamp"

echo "==> готово:"
ls -lh "$OUT" "$OUT/guest.img.stamp"
