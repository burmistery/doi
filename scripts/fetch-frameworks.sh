#!/usr/bin/env bash
# Builds the emulation engine used by the app.
#
# Requires macOS with Xcode 26, Homebrew, and network access. Produces
# Frameworks/QEMU.xcframework and Frameworks/Slirp.xcframework, which the Xcode
# project links against.
#
# Status: this script documents the intended pipeline. It has not been run
# end to end yet — the iOS build of QEMU is the first real task in the plan
# (openspec task 2.1) and will adjust these steps as it goes.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
"$ROOT/scripts/guard-main-build.sh"
WORK="$ROOT/.build/vendor"
FRAMEWORKS="$ROOT/Frameworks"
UTM_TAG="${UTM_TAG:-v4.7.4}"

mkdir -p "$WORK" "$FRAMEWORKS"

if [ ! -d "$WORK/UTM" ]; then
    echo "==> клонирую UTM $UTM_TAG"
    git clone --depth 1 --branch "$UTM_TAG" --recurse-submodules \
        https://github.com/utmapp/UTM.git "$WORK/UTM"
fi

echo "==> собираю QEMU и slirp для iOS (arm64)"
echo "    UTM держит патчи QEMU в Scripts/qemu-patches; сборка идёт через"
echo "    Scripts/build_dependencies.sh с --ios."
cd "$WORK/UTM"
if [ ! -x "./Scripts/build_dependencies.sh" ]; then
    echo "ОШИБКА: в этой версии UTM нет Scripts/build_dependencies.sh" >&2
    exit 1
fi

./Scripts/build_dependencies.sh --ios --arch arm64

echo "==> копирую собранные фреймворки"
find "$WORK/UTM" -maxdepth 4 -name "*.xcframework" -print
cp -R "$WORK"/UTM/*.xcframework "$FRAMEWORKS/" 2>/dev/null || true

echo "==> проверь Frameworks/ и при необходимости поправь пути в project.yml"
ls -la "$FRAMEWORKS"
