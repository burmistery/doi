#!/usr/bin/env bash
# Builds the guest image that ships inside the app.
#
# Output: dist/guest/rootfs.tar.zst (Alpine + dockerd + agent),
#         dist/guest/vmlinuz и dist/guest/initramfs-virt.
# Runs on Linux or macOS with Docker or Podman; does not need a Mac.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/dist/guest"
ALPINE_VERSION="${ALPINE_VERSION:-3.25}"
# Контейнерный движок: явный CONTAINER_CLI, иначе docker, иначе podman.
if [ -n "${CONTAINER_CLI:-}" ]; then
    CLI="$CONTAINER_CLI"
elif command -v docker >/dev/null 2>&1; then
    CLI=docker
elif command -v podman >/dev/null 2>&1; then
    CLI=podman
else
    echo "ОШИБКА: нужен docker или podman (или задайте CONTAINER_CLI)" >&2
    exit 1
fi
# Гость — arm64 (iPhone). Контейнер обязан быть той же архитектуры: собранный
# на x86 хосте rootfs несёт x86-бинарники, и ядро такого гостя не запускает
# («Exec format error» на /sbin/init). На Linux-хосте нужен binfmt (qemu-user).
GUEST_ARCH="${GUEST_ARCH:-arm64}"

mkdir -p "$OUT"
# Rootless podman maps container root to a subuid; a world-writable output
# directory is the simplest way to let both steps write their artifacts.
chmod 0777 "$OUT"
STARTED_AT="$(date +%s)"

if [ -f "$OUT/rootfs.tar.zst" ] && [ -f "$OUT/vmlinuz" ] && [ -f "$OUT/initramfs-virt" ] \
   && [ "${FORCE:-0}" != "1" ]; then
    echo "==> rootfs и initramfs уже собраны, пропускаю (FORCE=1 чтобы пересобрать)"
else
echo "==> rootfs Alpine $ALPINE_VERSION ($GUEST_ARCH) с dockerd"
# apk внутри arm64-контейнера идёт через эмуляцию и на медленном канале
# застревает на десятки минут. Если рядом лежит локальный кэш aarch64-пакетов
# (dist/apks, готовит scripts/fetch-apks.sh), ставим из него без сети.
APK_CACHE="${APK_CACHE:-$ROOT/dist/apks}"
MOUNT_CACHE=()
if ls "$APK_CACHE"/*.apk >/dev/null 2>&1; then
    echo "    пакеты из кэша: $APK_CACHE"
    MOUNT_CACHE=(-v "$APK_CACHE:/apks:ro,z")
fi
"$CLI" run --rm --privileged --platform "linux/$GUEST_ARCH" \
    --env GUEST_DEBUG_SHELL="${GUEST_DEBUG_SHELL:-0}" \
    -v "$OUT:/out" -v "$ROOT/guest/init:/guest-init:ro,z" "${MOUNT_CACHE[@]}" \
    "alpine:$ALPINE_VERSION" \
    /bin/sh -euc '
        if ls /apks/*.apk >/dev/null 2>&1; then
            apk add --no-network --allow-untrusted /apks/*.apk
        else
            # containerd-ctr — отдельный пакет с Alpine 3.25: без него в образе
            # нет /usr/bin/ctr, и stead-images-import не может импортировать образы.
            apk add --no-cache docker containerd-ctr docker-cli-compose openrc socat zstd util-linux e2fsprogs \
                linux-virt mkinitfs nftables
        fi
        # Штатный сервис docker в runlevel не ставим: dockerd поднимает
        # guest/init/stead-docker (см. причину в его комментарии).
        rc-update add cgroups boot

        # Ядро и initramfs. virtio_blk и ext4 в linux-virt — модули, поэтому
        # без initramfs ядро не видит ни одного диска и падает «VFS: Unable to
        # mount root fs». Образ с /lib/modules даёт mkinitfs собрать ровно тот
        # initramfs, который нужен этому ядру.
        KERNEL_RELEASE="$(ls /lib/modules | head -1)"
        mkinitfs -k "$KERNEL_RELEASE"
        cp /boot/vmlinuz-virt /out/vmlinuz
        cp /boot/initramfs-virt /out/initramfs-virt
        # mkinitfs кладёт initramfs с правами 0600: хост-сборка (не root) его не
        # прочтёт, prepare-guest.sh падает на «Permission denied».
        chmod 0644 /out/vmlinuz /out/initramfs-virt
        ls -la /out/vmlinuz /out/initramfs-virt

        # Отладочная консоль: getty на ttyAMA0 и root без пароля. Только для
        # сборок с GUEST_DEBUG_SHELL=1 — в обычный образ это не попадает.
        if [ "${GUEST_DEBUG_SHELL:-0}" = "1" ]; then
            echo "ttyAMA0::respawn:/sbin/getty -L ttyAMA0 115200 vt100" >> /etc/inittab
            sed -i "s|^root:[^:]*:|root::|" /etc/shadow
            echo "отладочная консоль включена"
        fi

        # Гостевой агент: отдаёт Docker API по TCP в сети VM.
        # В slirp-сети этот порт не виден снаружи; наружу он попадает только
        # через hostfwd, который добавляет приложение.
        cat > /usr/local/bin/stead-agent <<"AGENT"
#!/bin/sh
exec socat TCP-LISTEN:2375,fork,reuseaddr,bind=0.0.0.0 UNIX-CONNECT:/var/run/docker.sock
AGENT
        chmod +x /usr/local/bin/stead-agent

        # Автозапуск агента вместе с системой.
        cat > /etc/init.d/stead-agent <<"INIT"
#!/sbin/openrc-run
name="stead-agent"
command="/usr/local/bin/stead-agent"
command_background=true
pidfile="/run/stead-agent.pid"
depend() { after networking stead-data; }
INIT
        chmod +x /etc/init.d/stead-agent
        rc-update add stead-agent default

        # Диск данных: /dev/vdb монтируется в /var/lib/docker до старта докера.
        # Образы и контейнеры живут здесь, а не в корневой ФС, поэтому
        # корневой образ остаётся маленьким и хорошо сжимается.
        cat > /etc/init.d/stead-data <<"INIT"
#!/sbin/openrc-run
description="Docker data disk"
depend() { need localmount; before docker; }

start() {
    if [ ! -b /dev/vdb ]; then
        eerror "нет диска данных /dev/vdb"
        return 1
    fi
    if ! blkid /dev/vdb >/dev/null 2>&1; then
        einfo "форматирую диск данных"
        mkfs.ext4 -q -F -O ^metadata_csum -E lazy_itable_init=0,lazy_journal_init=0 /dev/vdb || return 1
    fi
    mkdir -p /var/lib/docker
    ebegin "монтирую диск данных"
    mount /dev/vdb /var/lib/docker
    eend $? || return 1
    # Состояние containerd тоже на диске данных: корень только для чтения.
    mkdir -p /var/lib/docker/containerd
    ln -sfn /var/lib/docker/containerd /var/lib/containerd
}

stop() {
    umount /var/lib/docker 2>/dev/null
    return 0
}
INIT
        chmod +x /etc/init.d/stead-data
        rc-update add stead-data default

        # Целостность: после старта служб корневая ФС переводится в режим
        # только для чтения, а всё изменяемое уезжает в tmpfs. Образы и данные
        # Docker и так на отдельном диске, поэтому писать в систему незачем.
        #
        # Текст скрипта берём из репозитория, а не из heredoc: у двух копий
        # (heredoc и guest/init/stead-lockdown) разошлись предупреждения, и
        # образ печатал «кто-то держит файл открытым» без виновника —
        # фразу 13.12 приняли за причину отказа сохранения состояния.
        cp /guest-init/stead-lockdown /etc/init.d/stead-lockdown
        chmod +x /etc/init.d/stead-lockdown
        rc-update add stead-lockdown default

        # Корень монтируется только для чтения: система не меняется во время
        # работы, образ можно проверять по digest и подменять целиком.
        # Всё изменяемое уезжает в tmpfs или на диск данных.
        cat >> /etc/fstab <<"FSTAB"
tmpfs /tmp tmpfs mode=1777,nosuid,nodev 0 0
tmpfs /var/log tmpfs mode=0755,nosuid,nodev 0 0
FSTAB
        # dhcpcd пишет resolv.conf при каждом старте; на ro-корне это
        # возможно только через симлинк в /run.
        # docker и podman держат /etc/resolv.conf смонтированным внутрь
        # контейнера: без umount замена файла на симлинк падает «Resource busy».
        umount /etc/resolv.conf 2>/dev/null || true
        rm -f /etc/resolv.conf
        ln -s /run/resolv.conf /etc/resolv.conf
        mkdir -p /var/lib/containerd

        tar -C / --exclude=./proc --exclude=./sys --exclude=./dev --exclude=./out \
            --exclude=./apks -c . | zstd -19 -T0 > /out/rootfs.tar.zst
        chmod 0644 /out/rootfs.tar.zst
    '
    # Пайплайн «собрал и упаковал» молча оставлял старый rootfs, если
    # команда внутри контейнера падала: проверяем, что архив действительно новый.
    if [ ! -f "$OUT/rootfs.tar.zst" ] || [ "$(stat -c %Y "$OUT/rootfs.tar.zst")" -lt "$STARTED_AT" ]; then
        echo "ОШИБКА: rootfs.tar.zst не пересобран (см. вывод контейнера выше)" >&2
        exit 1
    fi
fi

echo "==> готово: $OUT"
ls -la "$OUT"
