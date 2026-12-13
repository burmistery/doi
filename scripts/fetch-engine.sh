#!/usr/bin/env bash
# Кладёт в проект движок: dylib'ы QEMU для iOS (TCI) и rom-файлы.
#
# Источник — sysroot, который UTM собирает в своём CI (`Sysroot-ios-tci-arm64`).
# Собирать QEMU самим не нужно: там уже готовый aarch64-softmmu с TCG-интерпретатором,
# то есть без JIT — единственный вариант, разрешённый на iOS.
#
# Нужен авторизованный gh (артефакты приватны для анонимов).
#
#   ./scripts/fetch-engine.sh            # последний удачный артефакт
#   ARTIFACT_ID=16119253851 ./scripts/fetch-engine.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${WORK:-$HOME/sysroot-work}"
ARTIFACT_ID="${ARTIFACT_ID:-}"

mkdir -p "$WORK"

if [ -z "$ARTIFACT_ID" ]; then
    echo "==> ищу свежий Sysroot-ios-tci-arm64"
    ARTIFACT_ID="$(gh api "repos/utmapp/UTM/actions/artifacts?per_page=100" \
        --jq '[.artifacts[] | select(.name=="Sysroot-ios-tci-arm64" and .expired==false)][0].id')"
fi
[ -n "$ARTIFACT_ID" ] && [ "$ARTIFACT_ID" != "null" ] || { echo "артефакт не найден" >&2; exit 1; }
echo "==> артефакт $ARTIFACT_ID"

cd "$WORK"
if [ ! -f sysroot.tgz ]; then
    gh api "repos/utmapp/UTM/actions/artifacts/$ARTIFACT_ID/zip" > sysroot.zip
    unzip -oq sysroot.zip
fi

if [ ! -d sysroot-iOS-TCI-arm64/lib ]; then
    tar xzf sysroot.tgz --wildcards \
        'sysroot-iOS-TCI-arm64/lib/*.dylib' \
        'sysroot-iOS-TCI-arm64/lib/*.a' \
        'sysroot-iOS-TCI-arm64/include/*' \
        'sysroot-iOS-TCI-arm64/share/qemu/*' 2>/dev/null || true
fi

echo "==> копирую библиотеки в App/Frameworks"
mkdir -p "$ROOT/App/Frameworks"
for name in libqemu-aarch64-softmmu libglib-2.0.0 libgio-2.0.0 libgobject-2.0.0 \
            libgmodule-2.0.0 libpixman-1.0 libslirp.0 libffi.8 libintl.8 libiconv.2 \
            libpcre2-8.0 libzstd.1 libjpeg.62 libepoxy.0 libspice-server.1 \
            libvirglrenderer.1 libssl.1.1 libcrypto.1.1 libgstreamer-1.0.0 \
            libgstbase-1.0.0 libgstapp-1.0.0 libopus.0 libvulkan.1; do
    [ -f "$WORK/sysroot-iOS-TCI-arm64/lib/$name.dylib" ] \
        && cp "$WORK/sysroot-iOS-TCI-arm64/lib/$name.dylib" "$ROOT/App/Frameworks/"
done

echo "==> rom-файлы в App/Resources/bios"
mkdir -p "$ROOT/App/Resources/bios"
cp "$WORK"/sysroot-iOS-TCI-arm64/share/qemu/*.rom \
   "$WORK"/sysroot-iOS-TCI-arm64/share/qemu/*.bin \
   "$ROOT/App/Resources/bios/" 2>/dev/null || true

echo "==> правлю пути внутри dylib на @loader_path"
python3 "$ROOT/scripts/patch-dylibs.py" "$ROOT/App/Frameworks" | tail -1

# Запасной образ движка. iOS не выгружает загруженную библиотеку QEMU (в ней есть
# ObjC-класс, dlclose возвращает 0, а образ остаётся в памяти), поэтому повторный
# `qemu_init` в ней зовёт abort() на drive_config_groups. Второй файл в бандле —
# для dyld другой образ, со своими статическими таблицами: «Перезапустить среду»
# поднимает среду после отказа движка без перезапуска приложения. Цена — ещё
# ~190 МБ в приложении (одна такая попытка за запуск приложения).
cp "$ROOT/App/Frameworks/libqemu-aarch64-softmmu.dylib" \
   "$ROOT/App/Frameworks/libqemu-aarch64-softmmu-2.dylib"

echo "==> готово"
du -sh "$ROOT/App/Frameworks" "$ROOT/App/Resources/bios"
