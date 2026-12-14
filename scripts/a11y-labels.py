#!/usr/bin/env python3
"""Аудит подписей у кнопок без устройства.

Ищет в `App/Sources/Stead/*.swift` кнопки, у которых в теле нет текста: только
картинка (`Image(systemName:)`), без `.accessibilityLabel(...)`. Для зрячего это
иконка, для VoiceOver — «Кнопка» без имени.

    ./scripts/a11y-labels.py            # список нарушений, код возврата 1 если есть
    ./scripts/a11y-labels.py --verbose  # ещё и кнопки, которые прошли проверку

Почему скрипт, а не тест: SwiftUI-вид без устройства не собрать в дерево
доступности, а дерево на телефоне снимается только при включённом режиме
устройства (`devcheck.py a11y`). Эта проверка ловит самый частый регресс —
новую иконочную кнопку без подписи — на любом раннере, без iPhone.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCES = ROOT / "App/Sources/Stead"

BUTTON = re.compile(r"^\s*Button\b")
ICON_ONLY = re.compile(r"Image\(systemName:")
HAS_LABEL = re.compile(r"accessibilityLabel\(")
HAS_TEXT_LABEL = re.compile(r"(Label\(\s*\"|Text\(\s*\"|Label\(title|Text\(verbatim:)")


def body_of(lines: list[str], start: int) -> tuple[str, int]:
    """Кнопка с её модификаторами: от строки `Button` до конца цепочки `.метод(...)`.

    Модификаторы важны: `.accessibilityLabel(...)` стоит **после** закрывающей
    скобки замыкания, и обрезка по скобкам объявила бы подписанную кнопку
    безымянной.
    """
    depth = 0
    collected: list[str] = []
    index = start
    while index < len(lines):
        line = lines[index]
        stripped = line.lstrip()
        # Кнопка закрыта и это не модификатор — цепочка закончилась.
        if collected and depth <= 0 and not stripped.startswith("."):
            break
        collected.append(line)
        depth += line.count("{") - line.count("}")
        depth += line.count("(") - line.count(")")
        index += 1
    return "\n".join(collected), index


def audit(path: Path, verbose: bool) -> tuple[list[str], int]:
    problems: list[str] = []
    checked = 0
    lines = path.read_text().splitlines()
    for number, line in enumerate(lines):
        if not BUTTON.match(line):
            continue
        body, _ = body_of(lines, number)
        checked += 1
        if not ICON_ONLY.search(body):
            continue
        if HAS_LABEL.search(body) or HAS_TEXT_LABEL.search(body):
            if verbose:
                print(f"ок   {path.name}:{number + 1}")
            continue
        problems.append(f"{path.name}:{number + 1}: кнопка с иконкой без accessibilityLabel")
    return problems, checked


def main() -> int:
    verbose = "--verbose" in sys.argv[1:]
    # Путь можно задать: на нём проверяется сам аудит (кнопка без подписи
    # обязана быть найдена, кнопка с подписью — нет).
    sources = SOURCES
    for argument in sys.argv[1:]:
        if argument.startswith("--sources="):
            sources = Path(argument.split("=", 1)[1]).resolve()
    files = sorted(sources.glob("*.swift"))
    if not files:
        print(f"нет исходников в {sources}", file=sys.stderr)
        return 1
    problems: list[str] = []
    total = 0
    for path in files:
        found, checked = audit(path, verbose)
        problems.extend(found)
        total += checked
    print(f"кнопок проверено: {total}")
    if problems:
        print("\n".join(problems))
        print(f"\nбезымянных кнопок: {len(problems)}")
        return 1
    print("безымянных кнопок нет")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
