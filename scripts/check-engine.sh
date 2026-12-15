#!/usr/bin/env bash
# Проверка движка до сборки приложения.
#
#   1. Frameworks/libqemu-aarch64-softmmu.dylib есть и не пуст;
#   2. в нём есть символы qemu_init и qemu_main_loop (их ищет dlsym в
#      App/Sources/QEMUShim/shim.c);
#   3. рядом лежат rom-файлы (Resources/bios).
#
#   scripts/check-engine.sh [<каталог App>]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${1:-$ROOT/App}"
LIB="$APP/Frameworks/libqemu-aarch64-softmmu.dylib"
BIOS="$APP/Resources/bios"

info() { printf '==> %s\n' "$*"; }
die()  { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

[ -f "$LIB" ] || die "нет движка: $LIB — выполните ./scripts/fetch-engine.sh"

size="$(wc -c < "$LIB" | tr -d ' ')"
[ "$size" -gt 1048576 ] || die "движок слишком мал: $LIB — $size байт"

for symbol in qemu_init qemu_main_loop; do
    grep -qa -- "$symbol" "$LIB" \
        || die "в $LIB нет символа $symbol: движок собран не для qemu-system-aarch64 softmmu"
done

[ -f "$BIOS/efi-virtio.rom" ] || die "нет rom-файлов QEMU: $BIOS/efi-virtio.rom — выполните ./scripts/fetch-engine.sh"

info "движок готов"
