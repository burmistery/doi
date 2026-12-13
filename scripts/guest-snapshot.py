#!/usr/bin/env python3
"""Снимок диска данных Stead с iPhone: копируются только занятые блоки.

Зачем: `Library/Application Support/Guest/docker-data.img` — 64 ГиБ «на бумаге»,
а физически занято от единиц до сотен МиБ (файл разреженный). Тащить 64 ГиБ по
USB нельзя, поэтому карта занятого берётся из самого образа: это ext4, и её
групповые битмапы говорят, какие блоки размечены.

Битмап — верхняя граница: `mke2fs` с ленивой инициализацией таблиц инодов
помечает их занятыми, ни разу не записав (512 групп × 2 МиБ таблиц — гигабайт
«занятых» нулей при 17 МиБ настоящих данных). Поэтому второй шаг — не писать в
снимок участки, целиком заполненные нулями: в разреженном файле они и так
читаются нулями, а снимок остаётся размером с реальные данные.

Снимок crash-consistent, как любая копия живой системы: журнал ext4 лежит в
размеченных блоках и копируется тоже, поэтому при первом монтировании хост
проиграет журнал. Проверка делает это на отдельной копии (`e2fsck -fy`), чтобы
сам снимок остался байт-в-байт таким, каким его сняли.

    guest-snapshot.py <куда.img> [--bundle ID] [--chunk-mib 4] [--dry-run]

Рядом со снимком кладутся containers.cache.json, images.cache.json, ports.json,
bindings.json, custom-services.json и manifest.json (что и когда снято).

Только чтение: файл на устройстве открывается с O_RDONLY, ничего не пишется и
не меняется. Пускать интерпретатором pymobiledevice3 — scripts/devcheck.py
подбирает его сам.
"""

from __future__ import annotations

import argparse
import asyncio
import datetime
import json
import os
import random
import struct
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from shutil import which
from typing import NoReturn

sys.path.insert(0, str(Path(__file__).resolve().parent))
from device_gate import require_device_ok  # noqa: E402  — режим устройства: off/allow/auto

GUEST_DIR = "Library/Application Support/Guest"
IMAGE = f"{GUEST_DIR}/docker-data.img"
SIDECARS = (
    "containers.cache.json",
    "images.cache.json",
    "ports.json",
    "bindings.json",
    "custom-services.json",
)
EXT4_MAGIC = 0xEF53
EXT4_FEATURE_INCOMPAT_META_BG = 0x10
EXT4_FEATURE_INCOMPAT_64BIT = 0x80
#: Мельче этого участка в снимок не пишем: килобайты нулей в разреженном файле
#: ничего не стоят, а решение по кускам мельче 64 КиБ — лишние вызовы.
ZERO_GRAIN = 64 << 10
PROGRESS_STEP = 512 << 20
#: Сколько случайных размеченных блоков перепроверить с устройства после копии.
VERIFY_BLOCKS = 64
#: Секунды устройства считаются от 2001-01-01, а не от 1970-го.
APPLE_EPOCH_OFFSET = 978307200


def report(msg: str = "") -> None:
    print(msg, flush=True)


def die(msg: str, code: int = 1) -> NoReturn:
    print(f"ОШИБКА: {msg}", file=sys.stderr, flush=True)
    raise SystemExit(code)


def apple_time(seconds: float) -> str:
    """Время устройства по-местному."""
    moment = datetime.datetime.fromtimestamp(seconds + APPLE_EPOCH_OFFSET, datetime.timezone.utc)
    return moment.astimezone().strftime("%Y-%m-%d %H:%M:%S")


@dataclass(frozen=True)
class Superblock:
    block_size: int
    blocks_count: int
    first_data_block: int
    blocks_per_group: int
    inode_size: int
    desc_size: int
    incompat: int

    @property
    def groups(self) -> int:
        span = self.blocks_count - self.first_data_block
        return -(-span // self.blocks_per_group)

    @property
    def group_descriptor_offset(self) -> int:
        return (self.first_data_block + 1) * self.block_size


def parse_superblock(raw: bytes) -> Superblock:
    if len(raw) < 1024:
        die("суперблок ext4 не прочитан: файл короче 2 КиБ")
    magic, = struct.unpack_from("<H", raw, 0x38)
    if magic != EXT4_MAGIC:
        die(
            f"docker-data.img — не ext4 (magic {magic:#06x}): карту занятого взять неоткуда. "
            "Проверь, чем приложение создаёт диск данных.",
            3,
        )
    blocks_lo, = struct.unpack_from("<I", raw, 0x04)
    first_data_block, = struct.unpack_from("<I", raw, 0x14)
    log_block_size, = struct.unpack_from("<I", raw, 0x18)
    blocks_per_group, = struct.unpack_from("<I", raw, 0x20)
    inode_size, = struct.unpack_from("<H", raw, 0x58)
    incompat, = struct.unpack_from("<I", raw, 0x60)
    desc_size, = struct.unpack_from("<H", raw, 0xFE)
    blocks_hi = 0
    if incompat & EXT4_FEATURE_INCOMPAT_64BIT:
        blocks_hi, = struct.unpack_from("<I", raw, 0x150)
    if incompat & EXT4_FEATURE_INCOMPAT_META_BG:
        die("ext4 с META_BG не поддержан: разложить группы нечем", 3)
    return Superblock(
        block_size=1024 << log_block_size,
        blocks_count=blocks_lo | (blocks_hi << 32),
        first_data_block=first_data_block,
        blocks_per_group=blocks_per_group,
        inode_size=inode_size or 128,
        desc_size=desc_size or 32,
        incompat=incompat,
    )


def bitmap_blocks(gdt: bytes, sb: Superblock) -> list[int]:
    """Номера блоков с групповыми битмапами — по одной на группу."""
    result = []
    for group in range(sb.groups):
        desc = gdt[group * sb.desc_size:(group + 1) * sb.desc_size]
        if len(desc) < sb.desc_size:
            die(f"таблица дескрипторов обрезана на группе {group}")
        lo, = struct.unpack_from("<I", desc, 0x00)
        hi = struct.unpack_from("<I", desc, 0x20)[0] if sb.desc_size >= 64 else 0
        result.append(lo | (hi << 32))
    return result


def allocated_runs(bitmaps: list[bytes], sb: Superblock) -> list[tuple[int, int]]:
    """Склеивает занятые блоки в непрерывные участки (первый блок, сколько блоков)."""
    runs: list[tuple[int, int]] = []
    for group, data in enumerate(bitmaps):
        base = sb.first_data_block + group * sb.blocks_per_group
        limit = min(sb.blocks_per_group, sb.blocks_count - base)
        bits = int.from_bytes(data, "little") & ((1 << limit) - 1)
        while bits:
            low = bits & -bits
            block = base + low.bit_length() - 1
            if runs and runs[-1][0] + runs[-1][1] == block:
                runs[-1] = (runs[-1][0], runs[-1][1] + 1)
            else:
                runs.append((block, 1))
            bits ^= low
    return runs


async def read_exact(read, offset: int, length: int) -> bytes:
    """Читает ровно `length` байт (меньше — только в конце файла).

    `read(смещение, сколько)` — либо чтение с устройства по AFC-подобным
    смещениям, либо обычный файл: карта ext4 и копирование от источника не
    зависят и проверяются на хосте без телефона.
    """
    parts: list[bytes] = []
    have = 0
    while have < length:
        chunk = await read(offset + have, length - have)
        if not chunk:
            break
        parts.append(chunk)
        have += len(chunk)
    return b"".join(parts)


async def map_allocations(read, size: int) -> tuple[Superblock, list[tuple[int, int]]]:
    """Суперблок и участки размеченных блоков — по битмапам групп."""
    sb = parse_superblock(await read_exact(read, 1024, 1024))
    gdt = await read_exact(read, sb.group_descriptor_offset, sb.groups * sb.desc_size)
    bitmaps = []
    for block in bitmap_blocks(gdt, sb):
        data = await read_exact(read, block * sb.block_size, sb.block_size)
        if len(data) != sb.block_size:
            die(f"битмап блока {block} прочитан не целиком ({len(data)} Б)")
        bitmaps.append(data)
    return sb, allocated_runs(bitmaps, sb)


def write_used(out_fd: int, offset: int, data: bytes) -> int:
    """Пишет только непронулевые куски; нули остаются дырами разреженного файла."""
    written = 0
    for start in range(0, len(data), ZERO_GRAIN):
        piece = data[start:start + ZERO_GRAIN]
        if piece.count(0) == len(piece):
            continue
        os.pwrite(out_fd, piece, offset + start)
        written += len(piece)
    return written


async def copy_runs(
    read,
    out_fd: int,
    runs: list[tuple[int, int]],
    block_size: int,
    chunk: int,
) -> tuple[int, int]:
    read_total = written_total = 0
    started = time.time()
    next_progress = PROGRESS_STEP
    for position, (block, count) in enumerate(runs, 1):
        offset = block * block_size
        end = offset + count * block_size
        while offset < end:
            data = await read_exact(read, offset, min(chunk, end - offset))
            if not data:
                break
            read_total += len(data)
            written_total += write_used(out_fd, offset, data)
            offset += len(data)
            if read_total >= next_progress:
                elapsed = time.time() - started
                report(
                    f"    {read_total / 2**20:6.0f} МиБ прочитано, "
                    f"{written_total / 2**20:6.1f} МиБ записано, "
                    f"{read_total / elapsed / 2**20:4.1f} МиБ/с, "
                    f"участок {position}/{len(runs)}"
                )
                next_progress += PROGRESS_STEP
    return read_total, written_total


async def compare_blocks(
    read,
    path: Path,
    runs: list[tuple[int, int]],
    block_size: int,
    samples: int,
) -> tuple[int, int]:
    """Перечитывает случайные размеченные блоки с устройства и сверяет со снимком."""
    weights = [count for _, count in runs]
    total = sum(weights)
    sample_count = min(samples, total)
    picked: list[int] = []
    rng = random.Random(20261213)
    while len(picked) < sample_count:
        block, count = rng.choices(runs, weights=weights, k=1)[0]
        candidate = block + rng.randrange(count)
        if candidate not in picked:
            picked.append(candidate)
    matched = 0
    with open(path, "rb") as handle:
        for block in picked:
            offset = block * block_size
            device = await read_exact(read, offset, block_size)
            handle.seek(offset)
            local = handle.read(len(device))
            matched += 1 if device == local else 0
    return matched, len(picked)


def ext4_header(path: Path) -> dict[str, str]:
    dumpe2fs = which("dumpe2fs")
    if dumpe2fs is None:
        return {}
    proc = subprocess.run([dumpe2fs, "-h", str(path)], capture_output=True, text=True)
    if proc.returncode != 0:
        return {}
    fields = {}
    for line in proc.stdout.splitlines():
        key, _, value = line.partition(":")
        fields[key.strip()] = value.strip()
    return fields


def verify_image(path: Path) -> tuple[bool, list[str]]:
    """Читается ли снимок хостом. Незакрытый журнал проигрываем на копии."""
    notes: list[str] = []
    debugfs = which("debugfs")
    e2fsck = which("e2fsck")

    fields = ext4_header(path)
    if not fields:
        return False, ["dumpe2fs не прочитал заголовок ext4 — снимок не образ"]
    notes.append(
        f"заголовок ext4 читается: блок {fields.get('Block size')} Б, "
        f"блоков {fields.get('Block count')}, файлов {fields.get('Inode count')}"
    )

    check_path = path
    if "needs_recovery" in fields.get("Filesystem features", ""):
        if e2fsck is None:
            return False, notes + ["в образе незакрытый журнал, а e2fsck нет — проигрывать нечем"]
        check_path = path.with_name(path.name + ".check")
        copied = subprocess.run(["cp", "--sparse=always", str(path), str(check_path)],
                                capture_output=True, text=True)
        if copied.returncode != 0:
            return False, notes + [f"копия для проверки не сделалась: {copied.stderr.strip()[:200]}"]
        replay = subprocess.run([e2fsck, "-fy", str(check_path)], capture_output=True, text=True)
        text = replay.stdout + replay.stderr
        # Проигранный журнал живой системы — обещанный crash-consistent снимок,
        # а не порча: сюда попадают только строки, которых при этом быть не должно.
        bad = [
            line for line in text.splitlines()
            if any(word in line for word in ("corrupt", "Checksum", "checksum", "UNEXPECTED", "not a valid"))
        ]
        if bad or replay.returncode not in (0, 1, 2):
            notes.append("журнал НЕ проигрался: " + "; ".join(bad[:3] or [text.strip()[-200:]]) )
            return False, notes
        notes.append("журнал проигран на копии (e2fsck -fy): замечаний к структуре нет")

    if debugfs is None:
        return False, notes + ["debugfs не найден — дерево каталогов не прочитать"]
    proc = subprocess.run([debugfs, "-R", "ls -l /", str(check_path)], capture_output=True, text=True)
    text = (proc.stdout + proc.stderr).strip()
    entries = [line for line in text.splitlines() if line.strip() and not line.startswith("debugfs ")]
    broken = any(
        word in text
        for word in ("Filesystem not open", "Bad magic", "corrupt", "could not", "does not match")
    )
    if check_path != path:
        check_path.unlink(missing_ok=True)
    if proc.returncode != 0 or broken or not entries:
        notes.append("debugfs не читает дерево: " + " | ".join(text.splitlines()[:4]))
        return False, notes
    notes.append(
        f"debugfs читает корень: {len(entries)} записей, среди них "
        + ", ".join(entry.split()[-1] for entry in entries[:8])
    )
    return True, notes


async def run(args: argparse.Namespace) -> int:
    # Только здесь нужен сам телефон: карта ext4 и копирование участков от
    # источника не зависят, и без pymobiledevice3 их можно проверить на хосте.
    from pymobiledevice3.remote.core_device.file_service import Domain, FileServiceService
    from pymobiledevice3.remote.userspace_tunnel import UserspaceRsdTunnel

    out_path = Path(args.output).expanduser()
    sidecar_dir = out_path.parent
    chunk = int(args.chunk_mib * 2**20)
    if out_path.exists():
        die(f"снимок уже есть: {out_path} (не перезаписываю)")

    async with UserspaceRsdTunnel(serial=args.udid) as rsd:
        async with FileServiceService(rsd, Domain.APP_DATA_CONTAINER, args.bundle) as fs:
            before = await fs.get_attributes(IMAGE)
            report(
                f"  устройство: docker-data.img длиной {before['size'] / 2**30:.1f} ГиБ, занято "
                f"{before['blocks'] * 512 / 2**20:.1f} МиБ (рождён {apple_time(before['creationTime'])})"
            )
            descriptor = await fs.open_file(IMAGE, os.O_RDONLY)

            async def read(offset: int, length: int) -> bytes:
                return await fs.read_file(descriptor, offset, length)

            try:
                started = time.time()
                sb, runs = await map_allocations(read, before["size"])
                allocated = sum(count for _, count in runs) * sb.block_size
                report(
                    f"  ext4: блок {sb.block_size} Б, групп {sb.groups}, размечено "
                    f"{allocated / 2**20:.0f} МиБ в {len(runs)} участках "
                    f"(битмапы за {time.time() - started:.1f} с)"
                )
                if args.dry_run:
                    report("  --dry-run: ничего не копирую")
                    return 0

                out_path.parent.mkdir(parents=True, exist_ok=True)
                started = time.time()
                with open(out_path, "wb") as handle:
                    read_total, written_total = await copy_runs(
                        read, handle.fileno(), runs, sb.block_size, chunk
                    )
                    os.ftruncate(handle.fileno(), before["size"])
                elapsed = time.time() - started
                matched, checked = await compare_blocks(
                    read, out_path, runs, sb.block_size, args.verify_blocks
                )
                after = await fs.get_attributes(IMAGE)
            finally:
                await fs.close_file(descriptor)

            sidecars = {}
            for name in SIDECARS:
                try:
                    payload = await fs.get_file_contents(f"{GUEST_DIR}/{name}")
                except Exception as error:  # файла может просто не быть
                    sidecars[name] = f"нет ({str(error).split(':')[-1].strip()})"
                    continue
                (sidecar_dir / name).write_bytes(payload)
                sidecars[name] = f"{len(payload)} Б"

    stats = out_path.stat()
    read_mib, written_mib = read_total / 2**20, written_total / 2**20
    image_mib = stats.st_blocks * 512 / 2**20
    device_mib = before["blocks"] * 512 / 2**20
    # Рождение, инод и длина — то, что чтение изменить не может. `blocks` пока
    # в гостя пишет dockerd, плавает сам по себе и порчей не является.
    unchanged = (
        after["creationTime"] == before["creationTime"]
        and after["inode"] == before["inode"]
        and after["size"] == before["size"]
    )

    report(f"  прочитано с телефона {read_mib:.1f} МиБ за {elapsed:.0f} с "
           f"({read_mib / max(elapsed, 0.01):.1f} МиБ/с)")
    report(f"  снимок: записано {written_mib:.1f} МиБ, на диске занимает {image_mib:.1f} МиБ "
           f"при длине {stats.st_size / 2**30:.1f} ГиБ")
    report(f"  для сравнения, на устройстве занято {device_mib:.1f} МиБ — снимок "
           f"{'сопоставим' if image_mib <= max(4 * device_mib, 64) else 'ЗАМЕТНО БОЛЬШЕ'}")
    report(f"  сверка блоков с устройством: {matched}/{checked} "
           f"{'совпали' if matched == checked else 'РАСХОДЯТСЯ'}")
    for name, state in sidecars.items():
        report(f"  рядом: {name} — {state}")
    report(f"  устройство не тронуто: рождение {'совпало' if unchanged else 'ИЗМЕНИЛОСЬ'} "
           f"({apple_time(before['creationTime'])}), занято было {device_mib:.1f} МиБ, "
           f"стало {after['blocks'] * 512 / 2**20:.1f} МиБ")

    ok, notes = verify_image(out_path)
    for note in notes:
        report(f"  проверка: {note}")
    report(f"  {'✓' if ok else '✗'} снимок {'читается' if ok else 'НЕ читается'} хостом: {out_path}")

    manifest = {
        "created": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        "bundle": args.bundle,
        "image": str(out_path),
        "device": {
            "size": before["size"],
            "blocks": before["blocks"],
            "occupied_bytes": before["blocks"] * 512,
            "occupied_after_bytes": after["blocks"] * 512,
            "creation_time": apple_time(before["creationTime"]),
            "modification_time": apple_time(before["modificationTime"]),
            "inode": before["inode"],
        },
        "ext4": {
            "block_size": sb.block_size,
            "blocks_count": sb.blocks_count,
            "groups": sb.groups,
            "allocated_bytes": allocated,
            "runs": len(runs),
        },
        "copy": {
            "read_bytes": read_total,
            "written_bytes": written_total,
            "image_allocated_bytes": stats.st_blocks * 512,
            "seconds": round(elapsed, 1),
            "chunk_bytes": chunk,
            "blocks_verified": checked,
            "blocks_matched": matched,
        },
        "device_unchanged": unchanged,
        "readable_by_host": ok,
        "sidecars": sidecars,
    }
    (sidecar_dir / "manifest.json").write_text(
        json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    if not unchanged:
        die("файл на устройстве изменился во время чтения — повтори снимок в покое", 5)
    if matched != checked:
        die("снимок расходится с устройством на выборочной сверке блоков", 6)
    if not ok:
        die("снимок не читается хостом: см. проверку выше", 4)
    return 0


def main() -> int:
    require_device_ok("scripts/guest-snapshot.py", sys.argv[1:])
    parser = argparse.ArgumentParser(description="Снимок docker-data.img с iPhone (только занятые блоки)")
    parser.add_argument("output", help="куда положить снимок, например dist/backups/2026-12-13/docker-data.img")
    parser.add_argument("--bundle", default=os.environ.get("STEAD_BUNDLE", "XTL-GNWR3RGYB2.dev.stead.app"))
    parser.add_argument("--udid", default=os.environ.get("STEAD_UDID") or None)
    parser.add_argument("--chunk-mib", type=float, default=4.0, help="сколько читать за один запрос, МиБ")
    parser.add_argument("--verify-blocks", type=int, default=VERIFY_BLOCKS,
                        help="сколько случайных блоков сверить с устройством после копии")
    parser.add_argument("--dry-run", action="store_true", help="только посчитать карту, не копировать")
    return asyncio.run(run(parser.parse_args()))


if __name__ == "__main__":
    raise SystemExit(main())
