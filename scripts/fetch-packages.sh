#!/usr/bin/env bash
# Локальные копии универсальных пакетов Stead (CodecKit, Ext4Kit, OCIKit,
# DockerAPIKit, DockerStoreKit, QEMUKit). Исходники живут в своих git-репозиториях
# github.com/burmistery/<Name>, сюда кладутся рабочей копией в .packages/<Name>,
# чтобы SwiftPM и xtool собирали проект без сети и Package.resolved.
#   ./scripts/fetch-packages.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/.packages"
PACKAGES=(CodecKit Ext4Kit OCIKit DockerAPIKit DockerStoreKit QEMUKit)
ORG="${STEAD_PACKAGES_ORG:-git@github.com:burmistery}"

mkdir -p "$DEST"
for name in "${PACKAGES[@]}"; do
    dir="$DEST/$name"
    if [ ! -d "$dir/.git" ]; then
        rm -rf "$dir"
        git clone -q --depth 1 "$ORG/$name.git" "$dir"
        printf '==> %s: склонирован\n' "$name"
    else
        # Копия только для сборки: всегда возвращаем её к origin/main
        # (правки в .packages/ не сохраняются, разрабатывать нужно в ~/Projects/<Name>).
        git -C "$dir" fetch -q --depth 1 origin main
        git -C "$dir" checkout -q -f FETCH_HEAD
    fi
    # Межпакетные зависимости в копиях — относительными путями: иначе SwiftPM
    # видит один пакет по двум адресам (git URL и путь) и конфликтует по identity.
    sed -E -i 's|\.package\(url: "git@github\.com:burmistery/([A-Za-z0-9]+)\.git", branch: "main"\)|.package(path: "../\1")|g' "$dir/Package.swift"
done
