#!/usr/bin/env python3
"""Разворачивает гостевые образы из App/Resources для запуска в QEMU.

Использование:
    guest-unpack.py <каталог с *-файлами> <куда развернуть>

guest.img.zlib — сплошной zlib-поток образа 2 ГБ; data.img — разреженный
диск: map.json (размер, block_size, runs [[offset, length]]) + zlib-поток
занятых участков. Приложение разворачивает их так же (Sources/SteadCore/SparseImage.swift, GuestAssets.swift).
"""
import json
import os
import sys
import zlib


def inflate_to_file(stream_path, output_path, chunk=1 << 20):
    decompressor = zlib.decompressobj()
    with open(stream_path, "rb") as source, open(output_path, "wb") as target:
        while True:
            data = source.read(chunk)
            if not data:
                break
            target.write(decompressor.decompress(data))
        target.write(decompressor.flush())


def unpack_sparse(stream_path, map_path, output_path, chunk=1 << 20):
    with open(map_path, "r", encoding="utf-8") as handle:
        card = json.load(handle)
    runs = [tuple(run) for run in card["runs"]]
    with open(output_path, "wb") as target:
        target.truncate(card["size"])
    decompressor = zlib.decompressobj()
    pending = b""
    index = 0
    with open(stream_path, "rb") as source, open(output_path, "r+b") as target:
        while index < len(runs):
            if not pending:
                data = source.read(chunk)
                if not data:
                    break
                pending = decompressor.decompress(data)
                if not pending:
                    continue
            offset, length = runs[index]
            take = min(length, len(pending))
            target.seek(offset)
            target.write(pending[:take])
            pending = pending[take:]
            if take == length:
                index += 1
            else:
                runs[index] = (offset + take, length - take)
        pending += decompressor.flush()
        while index < len(runs) and pending:
            offset, length = runs[index]
            take = min(length, len(pending))
            target.seek(offset)
            target.write(pending[:take])
            pending = pending[take:]
            if take == length:
                index += 1
            else:
                runs[index] = (offset + take, length - take)
    if index != len(runs):
        raise SystemExit(
            f"не хватило данных потока для data.img: записано {index} из {len(runs)} участков"
        )


def main():
    if len(sys.argv) != 3:
        raise SystemExit("использование: guest-unpack.py <resources> <output>")
    resources, output = sys.argv[1], sys.argv[2]
    os.makedirs(output, exist_ok=True)
    inflate_to_file(
        os.path.join(resources, "guest.img.zlib"),
        os.path.join(output, "guest.img"),
    )
    unpack_sparse(
        os.path.join(resources, "data.img.zlib"),
        os.path.join(resources, "data.img.map.json"),
        os.path.join(output, "data.img"),
    )
    unpack_sparse(
        os.path.join(resources, "images.img.zlib"),
        os.path.join(resources, "images.img.map.json"),
        os.path.join(output, "images.img"),
    )


if __name__ == "__main__":
    main()
