#!/usr/bin/env bash
# Пакеты Stead (BoltKit, CodecKit, Ext4Kit, OCIKit, DockerAPIKit, DockerStoreKit,
# QEMUKit) подключены git-сабмодулями в .packages/<Name>. Коммиты сабмодулей
# зафиксированы в этом репозитории, поэтому `git pull --recurse-submodules`
# (или `git pull` при `git config submodule.recurse true`) подтягивает и их.
# Скрипт доводит рабочую копию сабмодулей до зафиксированных коммитов.
#   ./scripts/fetch-packages.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

git submodule sync --recursive >/dev/null
git submodule update --init --recursive
