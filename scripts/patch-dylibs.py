#!/usr/bin/env python3
"""Переписывает пути динамических библиотек в Mach-O на @loader_path/<имя>.

Зачем: iOS-сборка QEMU из sysroot UTM ссылается на абсолютные пути вида
/Users/runner/actions/.../libglib-2.0.0.dylib — на телефоне их нет. Все
библиотеки кладутся рядом с исполняемым файлом приложения, поэтому каждая
ссылка становится @loader_path/<basename>.

install_name_tool на Linux нет, но поле имени в LC_ID_DYLIB/LC_LOAD_DYLIB —
это строка с запасом внутри команды загрузки: новое имя короче старого,
поэтому его можно записать на месте и добить нулями.

Использование:
    patch-dylibs.py <каталог с dylib>
"""
import os
import struct
import sys

MH_MAGIC_64 = 0xFEEDFACF
LC_LOAD_DYLIB = 0xC
LC_ID_DYLIB = 0xD
LC_LOAD_WEAK_DYLIB = 0x18 | 0x80000000
LC_REEXPORT_DYLIB = 0x1F | 0x80000000

NAMES = {
    LC_LOAD_DYLIB: "load",
    LC_ID_DYLIB: "id",
    LC_LOAD_WEAK_DYLIB: "weak",
    LC_REEXPORT_DYLIB: "reexport",
}


def patch(path: str) -> list[str]:
    with open(path, "rb") as handle:
        data = bytearray(handle.read())

    if len(data) < 32:
        return []
    magic, _, _, _, ncmds, sizeofcmds, _, _ = struct.unpack_from("<IiiIIIII", data, 0)
    if magic != MH_MAGIC_64:
        return [f"пропуск: не Mach-O 64 ({path})"]

    changes = []
    offset = 32
    for _ in range(ncmds):
        if offset + 8 > len(data):
            break
        cmd, cmdsize = struct.unpack_from("<II", data, offset)
        if cmdsize < 8 or offset + cmdsize > len(data):
            break
        if cmd in NAMES:
            name_offset = struct.unpack_from("<I", data, offset + 8)[0]
            start = offset + name_offset
            end = data.find(b"\0", start, offset + cmdsize)
            if end == -1:
                end = offset + cmdsize
            old = data[start:end].decode("utf-8", "replace")
            # Только пути сборки UTM: системные (/usr/lib, /System/...) трогать
            # нельзя — Metal и CoreFoundation обязаны остаться системными.
            if not (old.startswith("/Users/") or old.startswith("@rpath/")):
                offset += cmdsize
                continue
            base = os.path.basename(old)
            new = f"@loader_path/{base}"
            if len(new) <= end - start and old != new:
                data[start:start + len(new)] = new.encode()
                for i in range(start + len(new), end):
                    data[i] = 0
                changes.append(f"{os.path.basename(path)}: {NAMES[cmd]} {base}")
        offset += cmdsize

    if changes:
        with open(path, "wb") as handle:
            handle.write(data)
    return changes


def main():
    directory = sys.argv[1]
    total = 0
    for name in sorted(os.listdir(directory)):
        if not name.endswith(".dylib"):
            continue
        changes = patch(os.path.join(directory, name))
        for line in changes:
            print(" ", line)
        total += len(changes)
    print(f"правок: {total}")


if __name__ == "__main__":
    main()
