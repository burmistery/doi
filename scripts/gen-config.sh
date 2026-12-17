#!/usr/bin/env bash
# Генерирует код и конфиги из единственного источника config/stead.json:
#   App/Sources/Stead/AppConfig.swift      — константы приложения
#   guest/agent/config_gen.go              — константы гостевого агента
#   guest/init/stead.conf                  — shell-конфиг PID 1 гостя
#   App/xtool.yml                          — bundleID (правится точечно)
#   App/Support/Info.template.plist        — CFBundleDisplayName (точечно)
# Запускается из test.sh, ios.sh и guest/build.sh до сборки, поэтому любое
# изменение config/stead.json подхватывает весь код.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
exec python3 "$ROOT/scripts/gen_config.py" "$ROOT"
