#!/usr/bin/env python3
"""Проверка карты и копирования снимка без телефона.

`guest-snapshot.py` на устройстве проверяется только целиком (минута на
чтение), поэтому ядро — разбор ext4, склейка занятых участков, запись без
нулей — проверяется здесь на образе, собранном на хосте: 64 МиБ ext4 с
несколькими файлами. Копия обязана читаться `debugfs` и занимать на диске
меньше образа.

    ./scripts/test-guest-snapshot.py
"""

from __future__ import annotations

import asyncio
import importlib.util
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "guest-snapshot.py"
spec = importlib.util.spec_from_file_location("guest_snapshot", SCRIPT)
snapshot_module = importlib.util.module_from_spec(spec)
assert spec is not None and spec.loader is not None
# dataclasses ищут модуль в sys.modules по имени — без регистрации падают.
sys.modules["guest_snapshot"] = snapshot_module
spec.loader.exec_module(snapshot_module)

failures: list[str] = []


def check(condition: bool, what: str) -> None:
    if condition:
        print(f"  ✓ {what}")
    else:
        print(f"  ✗ {what}")
        failures.append(what)


def local_reader(path: Path):
    """Чтение по смещениям так же, как с устройства (файл, не mmap)."""
    handle = open(path, "rb")

    async def read(offset: int, length: int) -> bytes:
        handle.seek(offset)
        return handle.read(length)

    return read, handle


def make_image(directory: Path, size: Path = Path("64M")) -> Path:
    root = directory / "root"
    (root / "var/lib/docker/containers/abc123").mkdir(parents=True)
    (root / "var/lib/docker/containers/abc123/hostconfig.json").write_text('{"Image":"nginx"}\n')
    (root / "var/lib/docker/image/overlay2").mkdir(parents=True)
    (root / "var/lib/docker/image/overlay2/repositories.json").write_text("{}\n")
    (root / "var/lib/docker/volumes/данные/_data").mkdir(parents=True)
    (root / "var/lib/docker/volumes/данные/_data/заметка.txt").write_text("проверка\n" * 500)
    image = directory / "docker-data.img"
    subprocess.run(
        ["mke2fs", "-q", "-t", "ext4", "-F", "-b", "4096", "-d", str(root), str(image), str(size)],
        check=True,
        capture_output=True,
    )
    return image


def tree(image: Path) -> set[str]:
    proc = subprocess.run(["debugfs", "-R", "ls -l /", str(image)], capture_output=True, text=True)
    names = set()
    for line in proc.stdout.splitlines():
        fields = line.split()
        if len(fields) >= 8 and not line.startswith("debugfs "):
            names.add(fields[-1])
    return names


async def copy_whole_image(source: Path, target: Path) -> tuple[int, int, int, list[tuple[int, int]]]:
    """Копия тем же путём, что на устройстве: карта → чтение участков → запись без нулей."""
    read, handle = local_reader(source)
    try:
        size = source.stat().st_size
        sb, runs = await snapshot_module.map_allocations(read, size)
        with open(target, "wb") as out:
            read_total, written_total = await snapshot_module.copy_runs(
                read, out.fileno(), runs, sb.block_size, 1 << 20
            )
            os.ftruncate(out.fileno(), size)
        matched, checked = await snapshot_module.compare_blocks(read, target, runs, sb.block_size, 32)
    finally:
        handle.close()
    return read_total, written_total, matched * 1000 + checked, runs


def main() -> int:
    if shutil.which("mke2fs") is None or shutil.which("debugfs") is None:
        print("mke2fs/debugfs не найдены — проверка пропущена")
        return 0
    work = Path(tempfile.mkdtemp(prefix="snapshot-test-"))
    try:
        print("Образ 64 МиБ с ext4:")
        image = make_image(work)
        source_names = tree(image)
        check("var" in source_names, "исходный образ читается debugfs")

        print("Карта занятого по битмапам:")
        read, handle = local_reader(image)
        try:
            sb, runs = asyncio.run(snapshot_module.map_allocations(read, image.stat().st_size))
        finally:
            handle.close()
        check(sb.block_size == 4096, f"размер блока {sb.block_size}")
        check(sb.blocks_count == 16384, f"блоков {sb.blocks_count}")
        check(len(runs) > 0, f"участков размечено {len(runs)}")
        covered = sum(count for _, count in runs) * sb.block_size
        check(covered < image.stat().st_size, f"размечено {covered / 2**20:.1f} МиБ меньше длины образа")
        check(covered > 1 << 20, "размечено больше мегабайта (таблицы инодов и метаданные)")

        print("Снимок из карты:")
        target = work / "snapshot.img"
        read_total, written_total, packed, packed_runs = asyncio.run(copy_whole_image(image, target))
        check(read_total == covered, f"прочитано ровно столько, сколько размечено ({read_total} Б)")
        allocated = target.stat().st_blocks * 512
        check(allocated <= 4 << 20, f"снимок на диске занимает {allocated / 2**20:.1f} МиБ, а не 64")
        check(allocated > 0, "снимок не пустой")
        check(packed % 1000 == packed // 1000, f"сверка блоков {packed % 1000}/{packed // 1000} совпали")
        check(target.stat().st_size == image.stat().st_size, "длина снимка равна длине образа")

        print("Снимок читается хостом:")
        names = tree(target)
        check("var" in names, "debugfs читает корень снимка")
        report: list[str] = []
        ok, notes = snapshot_module.verify_image(target)
        check(ok, "verify_image считает снимок годным")
        for note in notes:
            print(f"    {note}")

        print("Содержимое файлов из снимка совпадает с исходным:")
        for relative in ("var/lib/docker/containers/abc123/hostconfig.json",
                         "var/lib/docker/volumes/данные/_data/заметка.txt"):
            for image_path, label in ((image, "исходный"), (target, "снимок")):
                dump = subprocess.run(
                    ["debugfs", "-R", f"cat /{relative}", str(image_path)], capture_output=True, text=True
                )
                if image_path == image:
                    original = dump.stdout
                else:
                    check(dump.stdout == original, f"{relative}: в снимке тот же байт-в-байт")

        print("Не-ext4 отвергается:")
        broken = work / "broken.img"
        broken.write_bytes(b"\0" * 8192)
        read, handle = local_reader(broken)
        try:
            asyncio.run(snapshot_module.map_allocations(read, 8192))
        except SystemExit as error:
            check(error.code == 3, f"код выхода {error.code} на не-ext4")
        else:
            check(False, "не-ext4 должен был отвергнуться")
        finally:
            handle.close()
    finally:
        shutil.rmtree(work, ignore_errors=True)

    print()
    if failures:
        print(f"ПРОВАЛ: {len(failures)} проверок — {', '.join(failures)}")
        return 1
    print("все проверки прошли")
    return 0


if __name__ == "__main__":
    sys.exit(main())
