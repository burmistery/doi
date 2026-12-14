#!/usr/bin/env bash
# Единый кэш гостевых ресурсов и движка — вне репозитория.
#
# Артефакты из .gitignore (ядро, initramfs, образы дисков, dylib'ы QEMU,
# rom-файлы) в git не входят, и держать их в рабочем дереве владельца нельзя:
# чистка `~/Projects/Stead` их уничтожает, а сборка из чужого worktree не
# находит. Поэтому всё готовое лежит в одном кэше пользователя:
#
#   ~/.cache/stead/guest/
#       vmlinuz, initramfs-virt, guest.img.zlib, data.img.zlib,
#       data.img.map.json, guest.img.stamp,
#       rootfs.tar.zst (исходник для пересборки образа при смене guest/init)
#   ~/.cache/stead/engine/
#       frameworks/*.dylib (пропатчены на @loader_path), bios/*
#
# Кэш не трогают ни guard-main, ни сборка, ни чистка рабочего дерева —
# удаление только явной командой: ./scripts/clear-cache.sh.
#
# Путь переопределяется STEAD_CACHE (нужен тестам и для отдельного кэша).
# На macOS — ~/Library/Caches/Stead.
#
# Подключается так (после set -euo pipefail):
#   source "$ROOT/scripts/cache-env.sh"

if [ -z "${STEAD_CACHE:-}" ]; then
    case "$(uname -s)" in
        Darwin) STEAD_CACHE="$HOME/Library/Caches/Stead" ;;
        *)      STEAD_CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/stead" ;;
    esac
fi
export STEAD_CACHE
STEAD_CACHE_GUEST="${STEAD_CACHE}/guest"
STEAD_CACHE_ENGINE="${STEAD_CACHE}/engine"

# Копирование больших артефактов: reflink (COW) на btrfs/xfs почти без места,
# на macOS и там, где он не поддержан, cp молча копирует байты.
stead_cp() { cp -a --reflink=auto "$@" 2>/dev/null || cp -a "$@"; }
