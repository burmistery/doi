#!/usr/bin/env python3
"""Карта приложения Stead в Obsidian — из настоящего прогона, а не из головы.

Карта строится из `run.json` последнего прохода `qa-walk.py`: каждый экран,
который проход снял, становится заметкой, а каждый элемент дерева доступности —
пунктом требования («на экране есть кнопка с такой подписью»). Поэтому карта по
построению соответствует телефону, а не представлению о нём.

    ./scripts/qa-map.py build            # обновить заметки в vault из последнего прогона
    ./scripts/qa-map.py check            # сравнить карту с последним прогоном, код 1 если разошлась
    ./scripts/qa-map.py build --run dist/qa/20261213-003825-stead-map

Расхождение означает одно из двух: правился код (и карту надо перестроить) или
телефон был не в том состоянии (и прогон надо повторить). Молча карта не
устаревает: `check` возвращает 1.

Что создаётся в vault (~/Obsidian/Hermes или $OBSIDIAN_VAULT_PATH):
    Stead/Карта приложения.md   схема экранов, итог последнего прогона, как проверить
    Stead/Экраны/<экран>.md     требования по экрану + снимок + соседи по маршруту
    Stead/Экраны/снимки/*.png   снимки из прогона
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import sys
from pathlib import Path
from typing import NoReturn

ROOT = Path(__file__).resolve().parent.parent
QA_DIR = ROOT / "dist/qa"
FOLDER = "Stead"


def die(msg: str) -> NoReturn:
    print(f"ОШИБКА: {msg}", file=sys.stderr)
    raise SystemExit(1)


def vault_path() -> Path:
    env = os.environ.get("OBSIDIAN_VAULT_PATH")
    if not env:
        dotenv = Path.home() / ".hermes/.env"
        if dotenv.exists():
            for line in dotenv.read_text(encoding="utf-8", errors="replace").splitlines():
                if line.strip().startswith("OBSIDIAN_VAULT_PATH="):
                    env = line.split("=", 1)[1].strip().strip('"')
                    break
    return Path(env) if env else Path.home() / "Documents/Obsidian Vault"


def latest_run(clean_only: bool = True) -> Path:
    """Последний прогон, а по умолчанию — последний без провалов: карта из
    прогона, где проверки падали, описывает не приложение, а его состояние."""
    runs = sorted((p for p in QA_DIR.glob("*") if (p / "run.json").exists()), reverse=True)
    if not runs:
        die("нет ни одного прогона с run.json: сначала ./scripts/qa-walk.py run <маршрут>")
    if clean_only:
        for run in runs:
            if json.loads((run / "run.json").read_text(encoding="utf-8")).get("провалов", 0) == 0:
                return run
        die("нет ни одного прогона без провалов — карта не строится из упавшего "
            "прохода; почини телефон и повтори, либо укажи --run явно")
    return runs[0]


def slug(name: str) -> str:
    return re.sub(r"[^0-9A-Za-zА-Яа-яЁё _.-]+", "-", name).strip("- ")


def load(run: Path) -> dict:
    data = json.loads((run / "run.json").read_text(encoding="utf-8"))
    frames = [f for f in data.get("кадры", []) if f.get("a11y")]
    if not frames:
        die(f"в прогоне {run.name} нет кадров с деревом доступности")
    return {"run": data, "dir": run, "frames": frames}


VOLATILE = re.compile(r"\s*·\s*\d+\s*с\b|\d+[.,]?\d*\s*(?:КБ|МБ|ГБ|KB|MB|GB)|\b\d{1,3}(?:\.\d{1,3}){3}\b")


def norm(caption: str) -> str:
    """Ключ сравнения: без секунд таймера, размеров и адресов — они меняются
    между двумя снимками одного и того же экрана и дают ложные расхождения."""
    return re.sub(r"\s+", " ", VOLATILE.sub(" ", caption)).strip()


def screens(frames: list[dict]) -> list[dict]:
    """Похожие деревья доступности — один экран. Без склейки маршрут, который
    дважды возвращается на вкладку, рождает фальшивые дубли-заметки."""
    out: list[dict] = []
    for frame in frames:
        key = {norm(l) for l in frame["a11y"]}
        twin = next((e for e in out
                     if len(key & e["keys"]) >= 0.7 * min(len(key), len(e["keys"]))), None)
        if twin is not None:
            twin["aliases"].append(frame["label"])
            continue
        entry = {"label": frame["label"], "a11y": frame["a11y"], "keys": key,
                 "png": frame.get("png", ""), "via": frame.get("via", ""), "aliases": []}
        out.append(entry)
    return out


def elements(note: Path) -> list[str]:
    """Пункты требований, уже записанные в заметке (для сверки)."""
    if not note.exists():
        return []
    return re.findall(r"^- `(.+)` — виден ", note.read_text(encoding="utf-8"), re.M)


def note_for(frame: dict, prev: str | None, nxt: str | None, run_name: str, when: str,
             route: str = "") -> str:
    label = frame["label"]
    lines = [
        "---",
        f"screen: {label}",
        f"source: {run_name}",
        f"updated: {when}",
        "tags: [stead, экран]",
        "---",
        "",
        f"# Экран: {label}",
        "",
        f"Часть карты: [[Карта приложения]]. Снят проходом `{run_name}` в {when}.",
        "",
    ]
    if frame.get("png"):
        lines += [f"![[{Path(frame['png']).stem}.png]]", ""]
    if frame.get("via"):
        lines += ["## Как попасть сюда", "",
                  f"```bash\n{frame['via']}\n```", "",
                  f"Координаты — доли нативной панели; весь маршрут "
                  f"`docs/qa/routes/{route or run_name}`.", ""]
    lines += ["## Требования (что обязано быть на экране)", "",
              "По одному пункту на элемент. Пропал элемент — либо регресс в коде, "
              "либо карта отстала; и то и другое ловит `./scripts/qa-map.py check`.", ""]
    for caption in frame["a11y"]:
        lines.append(f"- `{caption}` — виден {when}")
    if frame.get("aliases"):
        lines += ["", "Тот же экран встретился в кадрах: "
                  + ", ".join(f"«{a}»" for a in frame["aliases"]) + "."]
    lines += ["", "## Как проверить", "",
              "```bash", "./scripts/devcheck.py unlock \"<код>\"",
              "./scripts/qa-walk.py run docs/qa/routes/stead-map.route --sheet",
              "./scripts/qa-map.py check", "```", ""]
    nav = []
    if prev:
        nav.append(f"← [[{prev}]]")
    if nxt:
        nav.append(f"→ [[{nxt}]]")
    if nav:
        lines += [" · ".join(nav), ""]
    return "\n".join(lines)


def moc(screens: list[str], run: dict, run_name: str, when: str, failed: int) -> str:
    lines = [
        "---",
        "tags: [stead, карта]",
        f"source: {run_name}",
        f"updated: {when}",
        "---",
        "",
        "# Карта приложения Stead",
        "",
        "Строится не руками, а из прогона на телефоне: "
        "`./scripts/qa-walk.py run docs/qa/routes/stead-map.route --sheet`, "
        "затем `./scripts/qa-map.py build`. Каждый экран — заметка с требованиями; "
        "расхождение ловится `./scripts/qa-map.py check`.",
        "",
        f"Последний прогон: `{run_name}` в {when}, шагов {len(run.get('шаги', []))}, "
        f"провалов {failed}, занял {run.get('секунд', 0)} с.",
        "",
        "## Экраны",
        "",
        "| экран | что проверяет |",
        "|---|---|",
    ]
    for s in screens:
        lines.append(f"| [[{s}]] | требования экрана, снимок, соседи по маршруту |")
    lines += [
        "",
        "## Схема",
        "",
        "```mermaid",
        "graph LR",
        "  start([запуск])",
        *[f'  s{i}["{s}"]' for i, s in enumerate(screens)],
        "  start --> s0",
        *[f"  s{i} --> s{i + 1}" for i in range(len(screens) - 1)],
        "```",
        "",
        "## Проверки прогона",
        "",
        "| шаг | итог |",
        "|---|---|",
    ]
    for step in run.get("шаги", []):
        if not step.get("ok") and not step.get("error"):
            continue
        verdict = "PASS" if step.get("ok") else f"FAIL — {step.get('error', '')}"
        lines.append(f"| `{step['step']}` | {verdict} |")
    lines.append("")
    return "\n".join(lines)


def build(run_dir: Path, quiet: bool = False) -> tuple[int, list[tuple[str, int, int]]]:
    data = load(run_dir)
    run = data["run"]
    vault = vault_path() / FOLDER
    screens_dir = vault / "Экраны"
    shots_dir = screens_dir / "снимки"
    screens_dir.mkdir(parents=True, exist_ok=True)
    shots_dir.mkdir(parents=True, exist_ok=True)

    when = f"{run_dir.name[:4]}-{run_dir.name[4:6]}-{run_dir.name[6:8]} {run.get('started', '')}".strip()
    uniq = screens(data["frames"])
    names = [slug(f["label"]) for f in uniq]
    diffs = []
    for i, frame in enumerate(uniq):
        name = names[i]
        note = screens_dir / f"{name}.md"
        before = elements(note)
        after = frame["a11y"]
        diffs.append((name, len(before), len(after)))
        prev = names[i - 1] if i > 0 else None
        nxt = names[i + 1] if i + 1 < len(names) else None
        note.write_text(note_for(frame, prev, nxt, run_dir.name, when,
                                 run.get("route", "")), encoding="utf-8")
        if frame.get("png"):
            src = run_dir / frame["png"]
            if src.exists():
                shutil.copy2(src, shots_dir / f"{Path(frame['png']).stem}.png")

    (vault / "Карта приложения.md").write_text(
        moc(names, run, run_dir.name, when, run.get("провалов", 0)), encoding="utf-8")

    if not quiet:
        print(f"vault: {vault}")
        for name, before, after in diffs:
            mark = "=" if before == after else ("+" if before < after else "−")
            print(f"  {mark} {name}: требований было {before}, стало {after}")
    return run.get("провалов", 0), diffs


def check(run_dir: Path) -> int:
    """Сверка карты с последним прогоном. Код 1 и список расхождений, если разошлась."""
    data = load(run_dir)
    vault = vault_path() / FOLDER / "Экраны"
    bad = 0
    for frame in screens(data["frames"]):
        name = slug(frame["label"])
        on_disk = elements(vault / f"{name}.md")
        now = frame["a11y"]
        # Строка a11y иногда приходит обрезанной посередине отрисовки: тогда
        # записанное требование — префикс сегодняшнего. Это не расхождение.
        gone = [e for e in on_disk
                if not any(norm(n) == norm(e) or norm(n).startswith(norm(e)) for n in now)]
        new = [n for n in now
               if not any(norm(n) == norm(e) or norm(e).startswith(norm(n)) for e in on_disk)]
        if not on_disk:
            print(f"  ? {name}: заметки ещё нет — карта не построена")
            bad += 1
            continue
        if gone or new:
            bad += 1
            print(f"  ✗ {name}: пропало {len(gone)}, появилось {len(new)}")
            for e in gone[:8]:
                print(f"      − `{e}`")
            for e in new[:8]:
                print(f"      + `{e}`")
    if bad:
        print(f"\nкарта разошлась с телефоном на {bad} экран(ах): "
              "./scripts/qa-map.py build — перестроить, либо повторить прогон, "
              "если состояние телефона было не то")
        return 1
    print(f"карта совпадает с прогоном {run_dir.name}")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description="Карта приложения Stead в Obsidian из прогона на устройстве")
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name, help_text in (("build", "обновить заметки в vault"), ("check", "сверить карту с прогоном")):
        p = sub.add_parser(name, help=help_text)
        p.add_argument("--run", type=Path, help="каталог прогона (по умолчанию последний)")
    args = ap.parse_args()

    run_dir = args.run or latest_run()
    print(f"источник карты: {run_dir.name}")
    if not (run_dir / "run.json").exists():
        die(f"в {run_dir} нет run.json: нужен прогон qa-walk, а не пустой каталог")
    if args.cmd == "build":
        failed, _ = build(run_dir)
        if failed:
            print(f"\nв прогоне провалов: {failed} — это состояние телефона, "
                  "а не карты; смотри index.md прогона")
        return 0
    return check(run_dir)


if __name__ == "__main__":
    raise SystemExit(main())
