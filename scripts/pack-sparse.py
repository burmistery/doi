#!/usr/bin/env python3
"""Упаковывает разреженный образ диска в поток + карту размещения.

Зачем: диск данных для Docker — 16 ГБ «на бумаге», но реально занято
несколько мегабайт (суперблок, таблицы инодов, журнал). Класть в бандл
полный образ нельзя, а распаковывать гигабайты нулей на телефоне — долго и
бессмысленно.

Поэтому берём только занятые участки (SEEK_DATA/SEEK_HOLE), склеиваем их в
один поток, сжимаем zlib и рядом кладём карту: [смещение, длина]. Приложение
пишет куски по смещениям в разреженный файл и получает готовую ext4.

Использование:
    pack-sparse.py <образ> <поток.zlib> <карта.json>
"""
import json
import os
import sys
import zlib


def extents(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        size = os.fstat(fd).st_size
        position = 0
        result = []
        while position < size:
            try:
                start = os.lseek(fd, position, os.SEEK_DATA)
            except OSError:
                break
            end = os.lseek(fd, start, os.SEEK_HOLE)
            result.append((start, end - start))
            position = end
        return result
    finally:
        os.close(fd)


def main():
    image, stream_path, map_path = sys.argv[1:4]
    runs = extents(image)
    total = sum(length for _, length in runs)

    compressor = zlib.compressobj(9)
    with open(image, "rb") as source, open(stream_path, "wb") as target:
        for offset, length in runs:
            source.seek(offset)
            remaining = length
            while remaining > 0:
                chunk = source.read(min(remaining, 4 << 20))
                if not chunk:
                    break
                target.write(compressor.compress(chunk))
                remaining -= len(chunk)
        target.write(compressor.flush())

    with open(map_path, "w", encoding="utf-8") as handle:
        json.dump(
            {
                "size": os.path.getsize(image),
                "block_size": 4096,
                "runs": [[offset, length] for offset, length in runs],
            },
            handle,
        )

    print(f"занято {total / 1e6:.1f} МБ в {len(runs)} участках")
    print(f"поток: {os.path.getsize(stream_path) / 1e6:.1f} МБ")


if __name__ == "__main__":
    main()
