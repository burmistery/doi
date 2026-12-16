#!/usr/bin/env bash
# Собирает исходники гостевого образа: корневую ФС Alpine (aarch64),
# ядро и initramfs.
#
# Выход: dist/guest/rootfs.tar.zst, vmlinuz, initramfs-virt.
# Службы и настройки гостя в исходники не входят — их ставит
# scripts/prepare-guest.sh из guest/init.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${GUEST_BUILD_DIR:-$ROOT/dist/guest}"
ALPINE_VERSION="${ALPINE_VERSION:-3.25}"
GUEST_ARCH="${GUEST_ARCH:-arm64}"

if [ -n "${CONTAINER_CLI:-}" ]; then
    CLI="$CONTAINER_CLI"
elif command -v podman >/dev/null 2>&1; then
    CLI=podman
elif command -v docker >/dev/null 2>&1; then
    CLI=docker
else
    echo "ОШИБКА: нужен podman или docker (или задайте CONTAINER_CLI)" >&2
    exit 1
fi

mkdir -p "$OUT"
chmod 0777 "$OUT"
STARTED_AT="$(date +%s)"

if [ -f "$OUT/rootfs.tar.zst" ] && [ -f "$OUT/vmlinuz" ] && [ -f "$OUT/initramfs-virt" ] \
   && [ "${FORCE:-0}" != "1" ]; then
    echo "==> исходники гостя уже собраны (FORCE=1 — пересобрать)"
    exit 0
fi

echo "==> Alpine $ALPINE_VERSION ($GUEST_ARCH), docker"
# apk под эмуляцией идёт медленно; локальный кэш aarch64-пакетов
# (APK_CACHE, по умолчанию dist/apks) позволяет собрать без сети.
APK_CACHE="${APK_CACHE:-$ROOT/dist/apks}"
MOUNT_CACHE=()
if ls "$APK_CACHE"/*.apk >/dev/null 2>&1; then
    MOUNT_CACHE=(-v "$APK_CACHE:/apks:ro,z")
fi

"$CLI" run --rm --privileged --platform "linux/$GUEST_ARCH" \
    --env GUEST_DEBUG_SHELL="${GUEST_DEBUG_SHELL:-0}" \
    -v "$OUT:/out" "${MOUNT_CACHE[@]}" \
    "alpine:$ALPINE_VERSION" \
    /bin/sh -euc '
        if ls /apks/*.apk >/dev/null 2>&1; then
            apk add --no-network --allow-untrusted /apks/*.apk
        else
            apk add --no-cache docker containerd-ctr openrc socat zstd util-linux e2fsprogs e2fsprogs-extra \
                linux-virt mkinitfs
        fi
        rc-update add cgroups boot

        # virtio_blk и ext4 в linux-virt — модули: без initramfs ядро не видит
        # дисков. mkinitfs собирает initramfs под установленное ядро.
        KERNEL_RELEASE="$(ls /lib/modules | head -1)"
        mkinitfs -k "$KERNEL_RELEASE"
        cp /boot/vmlinuz-virt /out/vmlinuz
        cp /boot/initramfs-virt /out/initramfs-virt
        chmod 0644 /out/vmlinuz /out/initramfs-virt

        # Отладочная консоль: getty на ttyAMA0 и root без пароля. Только для
        # сборок с GUEST_DEBUG_SHELL=1.
        if [ "${GUEST_DEBUG_SHELL:-0}" = "1" ]; then
            echo "ttyAMA0::respawn:/sbin/getty -L ttyAMA0 115200 vt100" >> /etc/inittab
            sed -i "s|^root:[^:]*:|root::|" /etc/shadow
        fi

        # Изменяемое уезжает в tmpfs; resolv.conf — симлинк в /run, чтобы
        # dhcpcd мог его переписывать, а контейнеры видели актуальный DNS.
        cat >> /etc/fstab <<"FSTAB"
tmpfs /tmp tmpfs mode=1777,nosuid,nodev 0 0
tmpfs /var/log tmpfs mode=0755,nosuid,nodev 0 0
FSTAB
        umount /etc/resolv.conf 2>/dev/null || true
        rm -f /etc/resolv.conf
        ln -s /run/resolv.conf /etc/resolv.conf
        mkdir -p /var/lib/docker /var/lib/containerd /etc/runlevels/default

        tar -C / --exclude=./proc --exclude=./sys --exclude=./dev --exclude=./out \
            --exclude=./apks -c . | zstd -19 -T0 > /out/rootfs.tar.zst
        chmod 0644 /out/rootfs.tar.zst
    '

if [ ! -f "$OUT/rootfs.tar.zst" ] || [ "$(stat -c %Y "$OUT/rootfs.tar.zst")" -lt "$STARTED_AT" ]; then
    echo "ОШИБКА: rootfs.tar.zst не пересобран" >&2
    exit 1
fi

echo "==> исходники гостя готовы: $OUT"
