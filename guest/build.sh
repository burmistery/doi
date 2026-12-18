#!/usr/bin/env bash
# Собирает исходники минимального гостевого образа (aarch64): ядро Linux,
# initramfs и корневую ФС без Alpine, OpenRC и dockerd.
#
# В корневой ФС: static busybox, containerd + containerd-shim-runc-v2 + runc,
# iproute2, iptables-nft, e2fsprogs, нужные модули ядра, /sbin/init (PID 1 на
# shell) и stead-agent — минимальный Docker Engine API поверх containerd.
#
# Выход: dist/guest/rootfs.tar.zst, vmlinuz, initramfs-virt, stead-agent.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
"$ROOT/scripts/gen-config.sh"
. "$ROOT/guest/init/stead.conf"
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

if [ -z "${GO_BIN:-}" ]; then
    GO_BIN="$(command -v go || true)"
fi
if [ -z "$GO_BIN" ] || [ ! -x "$GO_BIN" ]; then
    GO_CACHE="${STEAD_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/stead}/go-toolchain"
    if [ -x "$GO_CACHE/go/bin/go" ]; then
        GO_BIN="$GO_CACHE/go/bin/go"
    else
        case "$(uname -m)" in
            x86_64|amd64) GO_HOST_ARCH=amd64 ;;
            aarch64|arm64) GO_HOST_ARCH=arm64 ;;
            *) echo "ОШИБКА: не знаю архитектуру для скачивания Go: $(uname -m)" >&2; exit 1 ;;
        esac
        GO_VERSION="${GO_VERSION:-1.24.6}"
        echo "==> go не найден в PATH — скачиваю Go $GO_VERSION ($GO_HOST_ARCH) в $GO_CACHE"
        mkdir -p "$GO_CACHE"
        TMP_GO="$(mktemp -d)"
        trap 'rm -rf "$TMP_GO"' EXIT
        curl -fsSL "https://go.dev/dl/go${GO_VERSION}.linux-${GO_HOST_ARCH}.tar.gz" |
            tar -xz -C "$TMP_GO"
        rm -rf "$GO_CACHE/go"
        mv "$TMP_GO/go" "$GO_CACHE/go"
        rm -rf "$TMP_GO"
        trap - EXIT
        GO_BIN="$GO_CACHE/go/bin/go"
    fi
fi
if [ ! -x "$GO_BIN" ]; then
    echo "ОШИБКА: не найден Go >= 1.24 (GO_BIN=/путь/к/go) для сборки stead-agent" >&2
    exit 1
fi

mkdir -p "$OUT"
chmod 0777 "$OUT"
STARTED_AT="$(date +%s)"

if [ -f "$OUT/rootfs.tar.zst" ] && [ -f "$OUT/vmlinuz" ] && [ -f "$OUT/initramfs-virt" ] \
   && [ -f "$OUT/$STEAD_AGENT_BINARY" ] && [ "${FORCE:-0}" != "1" ]; then
    echo "==> исходники гостя уже собраны (FORCE=1 — пересобрать)"
    exit 0
fi

echo "==> $STEAD_AGENT_BINARY (linux/$GUEST_ARCH, статически)"
(
    cd "$ROOT/guest/agent"
    CGO_ENABLED=0 GOOS=linux GOARCH="$GUEST_ARCH" GOTOOLCHAIN=local \
        "$GO_BIN" build -mod=readonly -trimpath -ldflags="-s -w" \
        -o "$OUT/$STEAD_AGENT_BINARY.tmp" .
)
mv -f "$OUT/$STEAD_AGENT_BINARY.tmp" "$OUT/$STEAD_AGENT_BINARY"
chmod 0644 "$OUT/$STEAD_AGENT_BINARY"

echo "==> минимальный гость: ядро + rootfs без Alpine/dockerd ($GUEST_ARCH)"
APK_CACHE="${APK_CACHE:-$ROOT/dist/apks}"
MOUNT_CACHE=()
if ls "$APK_CACHE"/*.apk >/dev/null 2>&1; then
    MOUNT_CACHE=(-v "$APK_CACHE:/apks:ro,z")
fi

"$CLI" run --rm --privileged --platform "linux/$GUEST_ARCH" \
    -v "$OUT:/out" \
    -v "$ROOT/guest/init:/init-src:ro" \
    "${MOUNT_CACHE[@]}" \
    "alpine:$ALPINE_VERSION" \
    /bin/sh -euc '
        . /init-src/stead.conf
        if ls /apks/*.apk >/dev/null 2>&1; then
            apk add --no-network --allow-untrusted /apks/*.apk
        else
            apk add --no-cache linux-virt containerd runc \
                iproute2 iptables e2fsprogs e2fsprogs-extra busybox-static \
                kmod zstd cpio
        fi

        KERNEL_RELEASE="$(ls /lib/modules | head -1)"
        cp /boot/vmlinuz-virt /out/vmlinuz
        chmod 0644 /out/vmlinuz

        # Свой минимальный initramfs без Alpine Init: static busybox, только
        # модули virtio_blk/ext4 и короткий /init, который монтирует корень и
        # делает switch_root. mkinitfs не нужен.
        IR=/initramfs
        rm -rf "$IR"
        mkdir -p "$IR/bin" "$IR/dev" "$IR/proc" "$IR/sys" "$IR/newroot" "$IR/modules"
        cp /bin/busybox.static "$IR/bin/busybox"
        for applet in $(/bin/busybox --list); do
            [ -n "$applet" ] && ln -sf busybox "$IR/bin/$applet"
        done
        : > /tmp/initramfs-modlist
        for m in virtio_blk ext4 jbd2 mbcache crc16; do
            modprobe -S "$KERNEL_RELEASE" --show-depends "$m" 2>/dev/null |
                awk "/^insmod /{print \$2}" >> /tmp/initramfs-modlist || true
        done
        awk "!seen[\$0]++" /tmp/initramfs-modlist > /tmp/initramfs-modlist.uniq
        mod_index=0
        while read -r src; do
            [ -n "$src" ] || continue
            mod_index=$((mod_index + 1))
            case "$src" in
                *.gz)  base="$(basename "$src" .gz)" ; gzip -dc "$src" > "$IR/modules/$(printf "%02d" "$mod_index")-$base" ;;
                *.zst) base="$(basename "$src" .zst)" ; zstd -dc "$src" > "$IR/modules/$(printf "%02d" "$mod_index")-$base" ;;
                *)     base="$(basename "$src")" ; cp "$src" "$IR/modules/$(printf "%02d" "$mod_index")-$base" ;;
            esac
        done < /tmp/initramfs-modlist.uniq
        cat > "$IR/init" <<"STEAD_INIT"
#!/bin/sh
PATH=/bin
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
mkdir -p /newroot /dev/pts /dev/shm
mount -t devpts devpts /dev/pts 2>/dev/null || true
for module in /modules/*.ko; do
    [ -f "$module" ] || continue
    insmod "$module" 2>/dev/null || true
done
waited=0
while [ ! -b /dev/vda ] && [ "$waited" -lt 30 ]; do
    mdev -s 2>/dev/null || true
    sleep 1
    waited=$((waited + 1))
done
if [ ! -b /dev/vda ]; then
    echo "stead-initramfs: нет /dev/vda" >/dev/console
    exec /bin/sh
fi
mount -t ext4 -o ro /dev/vda /newroot
if [ $? -ne 0 ]; then
    sleep 1
    mount -t ext4 -o ro /dev/vda /newroot
fi
if [ ! -x /newroot/sbin/init ]; then
    echo "stead-initramfs: нет /newroot/sbin/init" >/dev/console
    exec /bin/sh
fi
exec switch_root /newroot /sbin/init
STEAD_INIT
        chmod 0755 "$IR/init"
        (cd "$IR" && find . -print | cpio -o -H newc 2>/dev/null | gzip -9) > /out/initramfs-virt
        chmod 0644 /out/initramfs-virt

        R=/rootfs
        rm -rf "$R"
        mkdir -p "$R"/bin "$R"/sbin "$R"/usr/bin "$R"/usr/sbin "$R"/usr/local/bin \
                 "$R"/etc/containerd "$R"/proc "$R"/sys "$R"/dev "$R"/run \
                 "$R"/tmp "$R"/root "$R"/var/log "$R"/var/empty \
                 "$R$STEAD_STATE_DIR" "$R$STEAD_CONTAINER_DIR" "$R$STEAD_CONTAINERD_DIR" \
                 "$R"/lib "$R"/usr/lib

        cp /bin/busybox.static "$R/bin/busybox"
        for applet in $(/bin/busybox --list); do
            [ -n "$applet" ] && ln -sf busybox "$R/bin/$applet"
        done

        copy_with_libs() {
            src="$1"
            dst="$2"
            [ -e "$src" ] || { echo "нет $src" >&2; exit 1; }
            mkdir -p "$R$(dirname "$dst")"
            cp -L "$src" "$R$dst"
            chmod 0755 "$R$dst"
            ldd "$src" 2>/dev/null | awk "{for (i=1; i<=NF; i++) if (\$i ~ /^\//) print \$i}" | sort -u |
            while read -r lib; do
                [ -n "$lib" ] || continue
                mkdir -p "$R$(dirname "$lib")"
                cp -L "$lib" "$R$lib"
            done
        }

        copy_with_libs /usr/bin/containerd /usr/bin/containerd
        copy_with_libs /usr/bin/containerd-shim-runc-v2 /usr/bin/containerd-shim-runc-v2
        copy_with_libs /usr/bin/runc /usr/bin/runc
        copy_with_libs /sbin/ip /sbin/ip
        copy_with_libs /sbin/e2fsck /sbin/e2fsck
        copy_with_libs /sbin/mke2fs /sbin/mke2fs
        copy_with_libs /usr/sbin/dumpe2fs /usr/sbin/dumpe2fs
        copy_with_libs /usr/sbin/resize2fs /usr/sbin/resize2fs
        copy_with_libs /usr/sbin/xtables-nft-multi /usr/sbin/xtables-nft-multi
        ln -sf xtables-nft-multi "$R/usr/sbin/iptables"
        ln -sf xtables-nft-multi "$R/usr/sbin/ip6tables"
        # Корневые сертификаты HTTPS: без них гость не может скачать образ из
        # реестра при запуске контейнера (`POST /images/create`).
        mkdir -p "$R/etc/ssl/certs"
        [ -f /etc/ssl/certs/ca-certificates.crt ] || { echo "в сборочном контейнере нет /etc/ssl/certs/ca-certificates.crt" >&2; exit 1; }
        cp /etc/ssl/certs/ca-certificates.crt "$R/etc/ssl/certs/ca-certificates.crt"
        chmod 0644 "$R/etc/ssl/certs/ca-certificates.crt"
        ln -sf certs/ca-certificates.crt "$R/etc/ssl/cert.pem"
        # iptables подгружает цели/матчи (MASQUERADE, conntrack) как .so из
        # /usr/lib/xtables; без них «-j MASQUERADE» считается именем цепочки.
        mkdir -p "$R/usr/lib/xtables"
        cp /usr/lib/xtables/*.so "$R/usr/lib/xtables/"
        for lib in /usr/lib/xtables/*.so; do
            ldd "$lib" 2>/dev/null | awk "{for (i=1; i<=NF; i++) if (\$i ~ /^\//) print \$i}" | sort -u |
            while read -r dep; do
                [ -n "$dep" ] || continue
                mkdir -p "$R$(dirname "$dep")"
                cp -L "$dep" "$R$dep"
            done
        done
        cp "/out/$STEAD_AGENT_BINARY" "$R/usr/local/bin/$STEAD_AGENT_BINARY"
        chmod 0755 "$R/usr/local/bin/$STEAD_AGENT_BINARY"
        cp /init-src/init "$R/sbin/init"
        cp /init-src/stead.conf "$R/etc/stead.conf"
        chmod 0755 "$R/sbin/init"

        printf "root:x:0:0:root:/root:/bin/sh\nnobody:x:65534:65534:nobody:/var/empty:/sbin/nologin\n" > "$R/etc/passwd"
        printf "root:x:0:\nnobody:x:65534:\n" > "$R/etc/group"
        printf "%s\n" "$STEAD_HOSTNAME" > "$R/etc/hostname"
        printf "127.0.0.1\tlocalhost %s\n" "$STEAD_HOSTNAME" > "$R/etc/hosts"
        printf "nameserver %s\n" "$STEAD_GUEST_DNS" > "$R/etc/resolv.conf"
        printf "minimal-linux\n" > "$R/etc/stead-release"
        ln -sfn ../run "$R/var/run"

        # Минимальная конфигурация containerd: CRI, NRI и erofs-плагины не
        # нужны — работают только образы, снапшоты, контейнеры и runc.
        containerd config default > /tmp/containerd.toml
        sed -i "s/^disabled_plugins = \[\]/disabled_plugins = [\"io.containerd.grpc.v1.cri\", \"io.containerd.cri.v1.images\", \"io.containerd.cri.v1.runtime\", \"io.containerd.nri.v1.nri\", \"io.containerd.differ.v1.erofs\", \"io.containerd.mount-handler.v1.erofs\"]/" /tmp/containerd.toml
        cp /tmp/containerd.toml "$R/etc/containerd/config.toml"

        # Только нужные модули ядра, в порядке зависимостей и без сжатия.
        : > /tmp/modlist
        for m in virtio_net overlay veth bridge nf_tables nft_compat nft_masq nft_chain_nat xt_MASQUERADE; do
            modprobe -S "$KERNEL_RELEASE" --show-depends "$m" 2>/dev/null |
                awk "/^insmod /{print \$2}" >> /tmp/modlist || true
        done
        awk "!seen[\$0]++" /tmp/modlist > /tmp/modlist.uniq
        : > "$R/etc/stead-modules"
        while read -r src; do
            [ -n "$src" ] || continue
            rel="${src#/lib/modules/$KERNEL_RELEASE/}"
            case "$src" in
                *.gz)  dst="/lib/modules/stead/${rel%.gz}" ;;
                *.zst) dst="/lib/modules/stead/${rel%.zst}" ;;
                *)     dst="/lib/modules/stead/$rel" ;;
            esac
            mkdir -p "$R$(dirname "$dst")"
            case "$src" in
                *.gz)  gzip -dc "$src" > "$R$dst" ;;
                *.zst) zstd -dc "$src" > "$R$dst" ;;
                *)     cp "$src" "$R$dst" ;;
            esac
            printf "%s\n" "$dst" >> "$R/etc/stead-modules"
        done < /tmp/modlist.uniq

        # Проверка состава: в образе не должно быть Alpine, OpenRC и dockerd.
        for forbidden in /etc/alpine-release /sbin/openrc /usr/bin/apk /usr/bin/dockerd /etc/init.d /sbin/apk; do
            if [ -e "$R$forbidden" ]; then
                echo "ОШИБКА: в минимальном образе остался $forbidden" >&2
                exit 1
            fi
        done
        for required in /sbin/init "/usr/local/bin/$STEAD_AGENT_BINARY" /usr/bin/containerd \
                        /usr/bin/containerd-shim-runc-v2 /usr/bin/runc /sbin/ip \
                        /usr/sbin/iptables /sbin/e2fsck /usr/sbin/resize2fs \
                        /etc/ssl/certs/ca-certificates.crt; do
            [ -e "$R$required" ] || { echo "ОШИБКА: в образе нет $required" >&2; exit 1; }
        done

        tar -C "$R" --exclude=./proc --exclude=./sys --exclude=./dev -cf - . |
            zstd -19 -T0 > /out/rootfs.tar.zst
        chmod 0644 /out/rootfs.tar.zst
    '

if [ ! -f "$OUT/rootfs.tar.zst" ] || [ "$(stat -c %Y "$OUT/rootfs.tar.zst")" -lt "$STARTED_AT" ]; then
    echo "ОШИБКА: rootfs.tar.zst не пересобран" >&2
    exit 1
fi

echo "==> исходники минимального гостя готовы: $OUT"
