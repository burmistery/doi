#!/usr/bin/env bash
# Проверка движка до упаковки бандла.
#
# Сборка с устройством обязана содержать QEMU: без dylib приложение
# собирается, ставится и только потом говорит «Docker не запущен». Такой билд
# не выпускается — дефект `t_23e0fe3e` (заглушка «Docker не вкомпилирован:
# нужен QEMU.xcframework» в релизном пути 14.12).
#
# Проверяются три вещи:
#   1. файл `Frameworks/libqemu-aarch64-softmmu.dylib` есть и не пуст;
#   2. в нём есть символы `qemu_init` и `qemu_main_loop` — именно их ищет шов
#      (`dlsym` в `App/Sources/QEMUShim/shim.c`) и без них откажет уже на
#      телефоне;
#   3. рядом лежат rom-файлы (`Resources/bios`), без которых QEMU не создаёт
#      virtio-pci устройства.
#
#   scripts/check-engine.sh [<каталог App>]
#
# Код возврата ≠ 0 — сборку останавливать: заглушки в релизе запрещены.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${1:-$ROOT/App}"
LIB="$APP/Frameworks/libqemu-aarch64-softmmu.dylib"
BIOS="$APP/Resources/bios"

info() { printf '==> %s\n' "$*"; }
die() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

[ -f "$LIB" ] || die "нет движка: $LIB
         собрать: ./scripts/fetch-engine.sh (или ./scripts/fetch-frameworks.sh)
         приложение без QEMU не выпускается: это не «сборка без движка», а поломка."

size="$(wc -c < "$LIB" | tr -d ' ')"
[ "$size" -gt 1048576 ] || die "движок подозрительно мал: $LIB — $size байт (ожидается десятки мегабайт)"

# Символы ищем в самом файле: таблица символов Mach-O лежит в нём открытым
# текстом, поэтому чтение дешевле и надёжнее, чем разбор заголовков (nm для
# Mach-O на Linux-хосте есть не всегда).
for symbol in qemu_init qemu_main_loop; do
    if ! grep -qa -- "$symbol" "$LIB"; then
        die "в $LIB нет символа $symbol: движок собран не для нас (ждали qemu-system-aarch64 softmmu)"
    fi
done

[ -f "$BIOS/efi-virtio.rom" ] || die "нет rom-файлов QEMU: $BIOS/efi-virtio.rom — взять ./scripts/fetch-engine.sh"

info "движок на месте: $(basename "$LIB"), $((size / 1048576)) МБ, qemu_init + qemu_main_loop, rom-файлы есть"
