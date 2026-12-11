#!/usr/bin/env bash
# Builds the guest image that ships inside the app.
#
# Output: dist/guest/rootfs.tar.zst (Alpine + dockerd + agent) and dist/guest/vmlinuz.
# Runs on Linux or macOS with Docker or Podman; does not need a Mac.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/dist/guest"
ALPINE_VERSION="${ALPINE_VERSION:-3.25}"
CLI="${CONTAINER_CLI:-docker}"

mkdir -p "$OUT"
# Rootless podman maps container root to a subuid; a world-writable output
# directory is the simplest way to let both steps write their artifacts.
chmod 0777 "$OUT"

if [ -f "$OUT/rootfs.tar.zst" ] && [ "${FORCE:-0}" != "1" ]; then
    echo "==> rootfs уже собран, пропускаю (FORCE=1 чтобы пересобрать)"
else
echo "==> rootfs Alpine $ALPINE_VERSION с dockerd"
"$CLI" run --rm --privileged \
    -v "$OUT:/out" \
    "alpine:$ALPINE_VERSION" \
    /bin/sh -euc '
        apk add --no-cache docker docker-cli-compose openrc socat zstd util-linux
        rc-update add docker default
        rc-update add cgroups boot

        # Гостевой агент: отдаёт Docker API по TCP в сети VM.
        # В slirp-сети этот порт не виден снаружи; наружу он попадает только
        # через hostfwd, который добавляет приложение.
        cat > /usr/local/bin/doi-agent <<"AGENT"
#!/bin/sh
exec socat TCP-LISTEN:2375,fork,reuseaddr,bind=0.0.0.0 UNIX-CONNECT:/var/run/docker.sock
AGENT
        chmod +x /usr/local/bin/doi-agent

        # Автозапуск агента вместе с системой.
        cat > /etc/init.d/doi-agent <<"INIT"
#!/sbin/openrc-run
name="doi-agent"
command="/usr/local/bin/doi-agent"
command_background=true
pidfile="/run/doi-agent.pid"
depend() { need docker; }
INIT
        chmod +x /etc/init.d/doi-agent
        rc-update add doi-agent default

        tar -C / --exclude=./proc --exclude=./sys --exclude=./dev --exclude=./out \
            -c . | zstd -19 -T0 > /out/rootfs.tar.zst
    '
fi

echo "==> ядро"
"$CLI" run --rm -v "$OUT:/out" "alpine:$ALPINE_VERSION" /bin/sh -euc '
    apk add --no-cache linux-virt
    cp /boot/vmlinuz-virt /out/vmlinuz
'

echo "==> готово: $OUT"
ls -la "$OUT"
