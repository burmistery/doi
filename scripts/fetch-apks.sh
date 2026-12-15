#!/usr/bin/env bash
# Кладёт aarch64-пакеты Alpine в dist/apks — локальный кэш для guest/build.sh.
#
# Зачем: apk внутри arm64-контейнера идёт через эмуляцию (binfmt + qemu-user), и
# на медленном канале установка 85 пакетов застревает на десятки минут. Здесь
# пакеты скачивает обычный x86-контейнер: без эмуляции это минута.
#
#   ./scripts/fetch-apks.sh
#   FORCE=1 CONTAINER_CLI=podman ./guest/build.sh   # возьмёт пакеты из кэша
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="${APK_CACHE:-$ROOT/dist/apks}"
ALPINE_VERSION="${ALPINE_VERSION:-3.25}"
# podman есть почти всегда, docker — не обязательно; берём то, что установлено.
CLI="${CONTAINER_CLI:-$(command -v podman >/dev/null 2>&1 && echo podman || echo docker)}"
PACKAGES="docker containerd-ctr docker-cli-compose openrc socat zstd util-linux e2fsprogs linux-virt mkinitfs nftables"

mkdir -p "$DEST"
chmod 0777 "$DEST"
echo "==> качаю aarch64-пакеты Alpine $ALPINE_VERSION в $DEST"
"$CLI" run --rm -v "$DEST:/apks:z" "alpine:$ALPINE_VERSION" /bin/sh -ec "
    apk fetch --arch aarch64 --recursive --output /apks $PACKAGES
    echo \"пакетов: \$(ls /apks/*.apk | wc -l)\"
"
du -sh "$DEST"
