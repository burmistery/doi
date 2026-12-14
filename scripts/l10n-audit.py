#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only OR MIT
# Copyright (C) 2026 Stead contributors
"""Учёт строк интерфейса, которые ещё не вынесены в каталог.

Считает строковые литералы с кириллицей в коде приложения и ядра. Комментарии
и многострочные строки-образцы разбираются отдельно, иначе счёт растёт от
пояснений, а не от текста на экране.

    ./scripts/l10n-audit.py             # сводка по файлам
    ./scripts/l10n-audit.py --list      # каждый литерал: файл:строка:текст
    ./scripts/l10n-audit.py --max 480   # гейт: больше — код возврата 1

Ключи каталога (`L("settings.title")`) кириллицы не содержат и в счёт не идут —
это и есть признак вынесенной строки.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE_DIRS = ["App/Sources/Stead", "Sources/SteadCore"]
CYRILLIC = re.compile(r"[А-Яа-яЁё]")
# Файлы, где русский текст — данные, а не интерфейс.
SKIP_PARTS = ("/Tests/",)
# Снимок текущих утечек: с ним сверяется страж-тест
# `Tests/SteadCoreTests/LocalizationLeakTests.swift`. Формат строки —
# `путь<TAB>текст`, по одной на литерал, отсортировано.
DEFAULT_BASELINE = ROOT / "Tests/SteadCoreTests/Localization/code-literals.txt"


def literals(path: Path) -> list[tuple[int, str]]:
    """Строковые литералы файла со строками, где они начинаются.

    Комментарии (`//` и `/* */`) пропускаются: пояснение на русском — не текст
    интерфейса. Многострочные строки (`\"\"\"`) разбираются как одна строка.
    """
    text = path.read_text(encoding="utf-8")
    result: list[tuple[int, str]] = []
    index = 0
    line = 1
    length = len(text)
    while index < length:
        char = text[index]
        if char == "\n":
            line += 1
            index += 1
            continue
        if text.startswith("//", index):
            end = text.find("\n", index)
            index = length if end < 0 else end
            continue
        if text.startswith("/*", index):
            end = text.find("*/", index + 2)
            chunk = text[index:] if end < 0 else text[index : end + 2]
            line += chunk.count("\n")
            index = length if end < 0 else end + 2
            continue
        if text.startswith('"""', index):
            end = text.find('"""', index + 3)
            end = length if end < 0 else end
            body = text[index + 3 : end]
            result.append((line, body.strip()))
            line += body.count("\n")
            index = min(end + 3, length)
            continue
        if char == '"':
            start_line = line
            cursor = index + 1
            body_chars = []
            while cursor < length:
                current = text[cursor]
                if current == "\\" and cursor + 1 < length:
                    body_chars.append(text[cursor : cursor + 2])
                    cursor += 2
                    continue
                if current == '"':
                    cursor += 1
                    break
                if current == "\n":
                    line += 1
                body_chars.append(current)
                cursor += 1
            result.append((start_line, "".join(body_chars)))
            index = cursor
            continue
        index += 1
    return result


def one_line(text: str) -> str:
    """Одна строка снимка: переводы строк и табуляции — экранированными.

    В снимке `путь<TAB>текст` текст обязан быть одной строкой, иначе запись с
    многострочным литералом развалит файл на куски и страж начнёт ругаться на
    несуществующие утечки.
    """
    return text.replace("\\", "\\\\").replace("\n", "\\n").replace("\r", "").replace("\t", "\\t")


def scan() -> list[dict]:
    rows: list[dict] = []
    for directory in SOURCE_DIRS:
        for path in sorted((ROOT / directory).rglob("*.swift")):
            relative = "/" + str(path.relative_to(ROOT))
            if any(part in relative for part in SKIP_PARTS):
                continue
            for line, body in literals(path):
                if not CYRILLIC.search(body):
                    continue
                # Подпись ресурса/ключа и тестовые образцы — не текст на экране,
                # но и они перечисляются: список должен быть полным, решает глаз.
                rows.append(
                    {
                        "file": str(path.relative_to(ROOT)),
                        "line": line,
                        "text": body.strip(),
                    }
                )
    return rows


def main() -> int:
    parser = argparse.ArgumentParser(description="Строки интерфейса мимо каталога")
    parser.add_argument("--list", action="store_true", help="показать каждый литерал")
    parser.add_argument("--json", action="store_true", help="машинный вывод")
    parser.add_argument("--max", type=int, metavar="N", help="предел: больше — провал")
    parser.add_argument(
        "--baseline",
        nargs="?",
        const=str(DEFAULT_BASELINE),
        metavar="ФАЙЛ",
        help="записать снимок утечек (по умолчанию Tests/SteadCoreTests/Localization/code-literals.txt)",
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="сверить снимок с кодом: новые утечки — провал (то же делает тест)",
    )
    args = parser.parse_args()

    rows = scan()
    by_file: dict[str, int] = {}
    for row in rows:
        by_file[row["file"]] = by_file.get(row["file"], 0) + 1
    total = len(rows)

    if args.baseline:
        target = Path(args.baseline)
        lines = sorted(f"{one_line(row['file'])}\t{one_line(row['text'])}" for row in rows)
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text("\n".join(lines) + "\n", encoding="utf-8")
        print(f"снимок утечек записан: {target} — {total} строк")
        return 0

    if args.check:
        target = Path(args.baseline or DEFAULT_BASELINE)
        known = set(
            line.rstrip("\n") for line in target.read_text(encoding="utf-8").splitlines() if line.strip()
        )
        current = {f"{one_line(row['file'])}\t{one_line(row['text'])}" for row in rows}
        new = sorted(current - known)
        stale = sorted(known - current)
        if new:
            print("новые русские литералы мимо каталога:", file=sys.stderr)
            for line in new:
                print("  " + line.replace("\t", ": "), file=sys.stderr)
        if stale:
            print("вынесенные строки остались в снимке (обновите --baseline):", file=sys.stderr)
            for line in stale:
                print("  " + line.replace("\t", ": "), file=sys.stderr)
        return 1 if (new or stale) else 0

    if args.json:
        print(json.dumps({"total": total, "by_file": by_file, "rows": rows}, ensure_ascii=False, indent=2))
    elif args.list:
        for row in rows:
            print(f"{row['file']}:{row['line']}: {row['text']}")
        print(f"\nвсего: {total}")
    else:
        print("Строки с кириллицей вне каталога (русский текст прямо в коде):")
        for file, count in sorted(by_file.items(), key=lambda item: -item[1]):
            print(f"  {count:4d}  {file}")
        print(f"\nвсего: {total}")

    if args.max is not None and total > args.max:
        print(f"\nпровал: {total} > {args.max} — новые строки не должны появляться мимо каталога", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
