#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only OR MIT
"""Замер: время загрузки среды — только в баннере, не в карточках контейнеров.

Карточка `t_c2846e49`. Требование владельца: у каждой карточки контейнера нет ни
счётчика, ни подписи про подъём среды; время и фаза живут ровно в одном месте —
в баннере над списком. Поэтому доказательство строится на **счёте вхождений**:
пока среда поднимается, строка «среда загружается» (и форма «· N с») обязана
встречаться в дереве доступности ровно один раз — в баннере.

Один холодный старт, кадры и деревья на `t+10/30/60 с`, затем ожидание
готовности и контрольный снимок: баннер исчез, подписей про среду в карточках
по-прежнему нет.

    python3 scripts/measure/engine-gate.py [--out dist/meas/t_c2846e49]

Перед запуском: телефон разблокирован, приложение установлено. Скрипт сам гасит
и запускает приложение (это и есть «чистый запуск»), сам считает, ничего не
тапает — тапы по серой кнопке делает вызывающий.
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DEVCHECK = ROOT / "scripts" / "devcheck.py"

BANNER = "среда загружается"
COUNTER = re.compile(r"·\s*\d+\s*с")


def run(*args: str, timeout: int = 90) -> str:
    done = subprocess.run(
        [sys.executable, str(DEVCHECK), *args],
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    if done.returncode != 0:
        raise RuntimeError(f"devcheck {args} → {done.returncode}: {done.stderr.strip()}")
    return done.stdout


def a11y() -> str:
    return run("a11y")


def shot(path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    run("shot", str(path))


def sample(out: Path, tag: str) -> dict:
    """Снимок экрана и дерево доступности; факты — числами, а не словами."""
    tree = a11y()
    (out / f"{tag}-a11y.txt").write_text(tree, encoding="utf-8")
    png = out / f"{tag}.png"
    shot(png)
    lines = [line.strip() for line in tree.splitlines() if line.strip()]
    banner_lines = [line for line in lines if BANNER in line]
    counter_lines = [line for line in lines if COUNTER.search(line)]
    return {
        "tag": tag,
        "at": time.strftime("%H:%M:%S"),
        "tree": str(out / f"{tag}-a11y.txt"),
        "shot": str(png),
        "shot_bytes": png.stat().st_size if png.exists() else 0,
        "banner_occurrences": len(banner_lines),
        "counter_occurrences": len(counter_lines),
        "banner_lines": banner_lines,
        "counter_lines": counter_lines,
        "lines": len(lines),
    }


def wait_ready(out: Path, limit: float = 300.0) -> dict:
    """Готовность — по исчезновению баннера: среда встала, счётчик ушёл."""
    started = time.monotonic()
    while time.monotonic() - started < limit:
        tree = a11y()
        if BANNER not in tree:
            elapsed = round(time.monotonic() - started, 1)
            (out / "ready-a11y.txt").write_text(tree, encoding="utf-8")
            png = out / "ready.png"
            shot(png)
            lines = [line.strip() for line in tree.splitlines() if line.strip()]
            return {
                "ready_after_seconds": elapsed,
                "banner_occurrences": sum(1 for line in lines if BANNER in line),
                "counter_occurrences": sum(1 for line in lines if COUNTER.search(line)),
                "shot": str(png),
                "tree": str(out / "ready-a11y.txt"),
                "lines": len(lines),
            }
        time.sleep(4.0)
    raise RuntimeError("среда не поднялась за отведённое время (баннер не исчез)")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--out", default="dist/meas/t_c2846e49")
    parser.add_argument("--marks", default="10,30,60", help="моменты съёмки, секунды")
    args = parser.parse_args()

    out = Path(args.out)
    if not out.is_absolute():
        out = ROOT / out
    out.mkdir(parents=True, exist_ok=True)
    marks = sorted(int(value) for value in args.marks.split(",") if value.strip())

    # Чистый запуск: гасим приложение (гость уходит с нуля) и поднимаем заново.
    try:
        run("kill")
    except RuntimeError:
        pass  # уже не запущено — это и есть нужное состояние
    time.sleep(1.0)
    started = time.monotonic()
    run("launch", timeout=120)

    report: dict = {"prefix": out.name, "marks": marks, "samples": []}
    for mark in marks:
        while time.monotonic() - started < mark:
            time.sleep(0.5)
        report["samples"].append(sample(out, f"t{mark}"))

    report["ready"] = wait_ready(out)
    (out / "engine-gate.json").write_text(
        json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8"
    )

    print(f"{'t':>4} {'баннер':>7} {'счётчик':>8}  кадр")
    for item in report["samples"]:
        print(
            f"{item['tag']:>4} {item['banner_occurrences']:>7} "
            f"{item['counter_occurrences']:>8}  {item['shot']} ({item['shot_bytes']} Б)"
        )
    ready = report["ready"]
    print(
        f"готовность через {ready['ready_after_seconds']} с: баннер "
        f"{ready['banner_occurrences']} раз, счётчик {ready['counter_occurrences']} раз"
    )

    # Вердикт: пока грузится — ровно один баннер и ни одного счётчика в карточках;
    # после готовности — ничего про загрузку вообще.
    problems: list[str] = []
    for item in report["samples"]:
        if item["banner_occurrences"] != 1:
            problems.append(f"{item['tag']}: «{BANNER}» встречается {item['banner_occurrences']} раз, ждали 1")
        if item["counter_occurrences"] != 1:
            problems.append(f"{item['tag']}: «· N с» встречается {item['counter_occurrences']} раз, ждали 1 (баннер)")
    if ready["banner_occurrences"] or ready["counter_occurrences"]:
        problems.append(
            f"после готовности остались подписи: баннер {ready['banner_occurrences']}, "
            f"счётчик {ready['counter_occurrences']}"
        )
    report["problems"] = problems
    (out / "engine-gate.json").write_text(
        json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8"
    )
    if problems:
        print("ПРОВАЛ:")
        for problem in problems:
            print(" -", problem)
        return 1
    print("OK: время загрузки среды только в баннере, в карточках его нет")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
