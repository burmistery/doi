#!/usr/bin/env python3
"""Пакетный захват доказательств с iPhone по маршруту — без модели в цикле.

Зачем: интерактивный цикл «тап → скриншот → модель смотрит → тап» стоит 1–3
минуты на экран, потому что почти всё это время ждёт ответа модели, а не
телефона. Телефон отвечает за 2 секунды. Поэтому проход по экранам делается
одним заходом скрипта (модели внутри нет вообще), а разбор — потом, по готовым
артефактам: текст дерева доступности + один контактный лист со скриншотами.
Телефон на время разбора уже свободен: прогон вернул его в исходное состояние.

    ./scripts/qa-walk.py run docs/qa/routes/stead-map.route --sheet
    ./scripts/qa-walk.py run docs/qa/routes/smoke.route --no-shots
    ./scripts/qa-walk.py demo                       # пример маршрута

Маршрут — текстовый файл, одна команда на строку. `#` — комментарий.
После команды можно поставить `-> имя`: сразу после действия снимается
доказательство (скриншот + дерево доступности) с этим именем.

    launch                      вывести приложение на передний план
    snap <имя>                  снимок экрана + дерево доступности
    shot <имя>                  только снимок
    a11y <имя>                  только дерево доступности
    tap 0.5 0.35                касание (доли нативной ориентации)
    swipe 0.5 0.8 0.5 0.2 [с]   прокрутка: перетаскивание, 0.4 с по умолчанию
    hold 0.3 0.4 [с]            долгое нажатие (контекстное меню), 1.2 с
    press home|lock             аппаратная кнопка
    type "nginx"                ввод текста (раскладка телефона!)
    key backspace 3             служебные клавиши
    expect "Тома, Button" [с]   проверка: подстрока есть в дереве доступности (ждёт до 4 с)
    expect-not "Ошибка"         проверка: подстроки нет
    gone "Docker загружается" [с] ждать, пока подстрока пропадёт (по умолчанию 120 с)
    api /containers/json <имя>  запрос к dockerd внутри гостя: провал = провал
    api? /containers/json <имя> то же, но информационно: гость не поднят — не провал
    diff <кадр> <кадр>          изменился ли экран между кадрами (пиксели, без модели)
    vision <кадр> [вопрос]      что видно на кадре: локальная VLM (ollama на iGPU)
    log --grep POST <имя>       хвост журнала запросов приложения
    wait-log 'POST /containers/.*/start' 90
    sleep 2                     пауза для анимаций, не для ожидания API

Код разблокировки в маршрут не пишется никогда: телефон разблокируется руками
(`./scripts/devcheck.py unlock "<код>"`) до запуска прохода.

Упавший шаг не обрывает маршрут: остальные шаги всё равно собираются,
index.md пишется всегда, код возврата — 1.

Что получается в dist/qa/<время>-<имя маршрута>/:
    index.md    всё текстовое: шаги, тайминги, PASS/FAIL, деревья доступности
    NN-name.png снимки экрана (по умолчанию 50 % от 1320×2868)
    sheet.png   контактный лист (--sheet): все снимки одной картинкой
"""

from __future__ import annotations

import argparse
import concurrent.futures
import contextlib
import importlib.util
import io
import json
import os
import re
import shlex
import subprocess
import sys
import time
from pathlib import Path
from typing import NoReturn

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(Path(__file__).resolve().parent))
from device_gate import require_device_ok  # noqa: E402  — режим устройства: off/allow/auto

QA_DIR = ROOT / "dist/qa"
SHOT_SCALE = 0.5    # снимки на диске: 660×1434 вместо 1320×2868
SHEET_SCALE = 0.25  # кадры на контактном листе
API_TRIES = 2       # первый запрос к гостю после запуска даёт -1005: одна повторная попытка
API_WAIT = 3.0
GUEST_DOWN_MARKERS = ("Docker загружается", "Docker недоступен", "не удалось подключиться")
EXPECT_WAIT = 4.0  # сколько ждать появления элемента: тап по вкладке — это анимация
REVIEW_FILE = "index.md"


def die(msg: str) -> NoReturn:
    print(f"ОШИБКА: {msg}", file=sys.stderr)
    raise SystemExit(1)


def load_devcheck():
    path = ROOT / "scripts/devcheck.py"
    if not path.exists():
        die(f"нет {path}")
    spec = importlib.util.spec_from_file_location("devcheck", path)
    assert spec and spec.loader, f"не загружается {path}"
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


DC = load_devcheck()


# ---------------------------------------------------------------- устройство

def shot(path: Path) -> None:
    """Снимок экрана, ужатый до SHOT_SCALE: ~500 КБ → ~120 КБ, разбору хватает."""
    path.parent.mkdir(parents=True, exist_ok=True)
    raw = path.with_name(path.name + ".raw.png")
    DC.pmd3("developer", "core-device", "screen-capture", "screenshot", str(raw))
    try:
        from PIL import Image
    except ImportError:  # без PIL — снимок полного разрешения, но проход не рушится
        raw.replace(path)
        return
    try:
        im = Image.open(raw).convert("RGB")
        im.resize((int(im.width * SHOT_SCALE), int(im.height * SHOT_SCALE))).save(path, optimize=True)
    finally:
        raw.unlink(missing_ok=True)


def app_pid() -> str:
    """Живой pid приложения. Ноль — приложение не запущено, и любое дерево
    доступности после этого может быть устаревшим: проверять по нему нельзя."""
    try:
        return DC.current_pid().strip()
    except Exception:  # noqa: BLE001 — устройство отвалилось, это тоже «не запущено»
        return "0"


def require_alive(what: str) -> None:
    if app_pid() in ("", "0"):
        raise RuntimeError(f"приложение не запущено (pid 0) — {what}; "
                           "STEAD_LAUNCH=1 ./scripts/deploy-signed.sh")


def a11y_lines() -> list[str]:
    proc = DC.pmd3("developer", "accessibility", "list-items", check=False)
    raw = proc.stdout.strip()
    try:
        items = json.loads(raw)
    except json.JSONDecodeError:
        return [raw[:2000]] if raw else []
    return [i.get("caption", "") for i in items if i.get("caption")]


def api(path: str, tries: int = API_TRIES) -> str:
    """Docker API внутри гостя. Первый запрос после запуска приложения рвётся
    (-1005: hostfwd принимает TCP и сразу закрывает) — это не провал, а повод повторить."""
    last = ""
    for attempt in range(1, tries + 1):
        buf = io.StringIO()
        try:
            with contextlib.redirect_stdout(buf):
                DC.cmd_api([path])
            return buf.getvalue().strip()
        except SystemExit:
            last = (buf.getvalue().strip() or "команда api завершилась ошибкой").splitlines()[0]
        except Exception as exc:  # noqa: BLE001 — сеть гостя рвётся как угодно
            last = f"{type(exc).__name__}: {exc}"
        if attempt < tries:
            time.sleep(API_WAIT)
    raise RuntimeError(f"гость не ответил за {tries} попытки: {last}")


VLM_MODEL = os.environ.get("STEAD_VLM", "qwen2.5vl:3b")
VLM_URL = os.environ.get("STEAD_VLM_URL", "http://127.0.0.1:11434/api/generate")
VLM_PROMPT = (
    "Это скриншот приложения на iPhone. Перечисли дословно только то, что видно на экране: "
    "заголовок, подписи кнопок и вкладок, названия элементов списка. Одна строка — один элемент. "
    "Ничего не добавляй и не придумывай; чего не видно — не пиши."
)


def describe_shot(shots: dict[str, Path], label: str, question: str | None = None) -> dict:
    """Локальная VLM читает снимок и возвращает текст: единственный способ увидеть
    на экране то, чего нет в дереве доступности (вёрстка, наложения, текст в браузере).

    Модель локальная (ollama на iGPU), поэтому снимок не уходит наружу. Модель,
    адрес и вопрос переопределяются переменными STEAD_VLM, STEAD_VLM_URL и
    аргументом шага. Ответ — текст: он попадает в index.md и не требует второго
    обращения к модели при разборе.
    """
    import base64
    import urllib.request

    if label not in shots:
        raise RuntimeError(f"нет кадра «{label}» среди снятых в этом прогоне")
    png = shots[label]
    try:
        from PIL import Image
        rgb = png.with_name(png.name + ".rgb.png")
        Image.open(png).convert("RGB").save(rgb)  # iOS отдаёт 16-битный RGBA, VLM ждёт 8-бит
        payload = rgb
    except Exception:  # noqa: BLE001 — без PIL отправляем как есть
        payload = png
    body = json.dumps({
        "model": VLM_MODEL,
        "prompt": question or VLM_PROMPT,
        "images": [base64.b64encode(payload.read_bytes()).decode()],
        "stream": False,
        "options": {"temperature": 0, "num_predict": 400},
    }).encode()
    request = urllib.request.Request(VLM_URL, data=body, headers={"Content-Type": "application/json"})
    started = time.time()
    try:
        with urllib.request.urlopen(request, timeout=600) as response:
            text = json.load(response).get("response", "").strip()
    except Exception as exc:  # noqa: BLE001
        raise RuntimeError(
            f"локальная VLM не ответила ({type(exc).__name__}): "
            "нужен запущенный `OLLAMA_IGPU_ENABLE=1 ollama serve`"
        ) from exc
    finally:
        if payload != png:
            payload.unlink(missing_ok=True)
    return {"модель": VLM_MODEL, "сек": round(time.time() - started, 1), "текст": text}


def compare_shots(shots: dict[str, Path], a: str, b: str, tolerance: int = 12) -> dict:
    """Сравнение двух снимков без модели: доля изменившихся пикселей и рамка.

    Заменяет самый частый «посмотри на картинку» — изменился ли экран после
    действия. Пиксели считаются точные: 1320×2868 за доли секунды.
    """
    from PIL import Image, ImageChops

    for label in (a, b):
        if label not in shots:
            raise RuntimeError(f"нет кадра «{label}» среди снятых в этом прогоне")
    left = Image.open(shots[a]).convert("L")
    right = Image.open(shots[b]).convert("L")
    if left.size != right.size:
        return {"вывод": f"размеры разные: {left.size} и {right.size}", "доля": 1.0}
    diff = ImageChops.difference(left, right)
    box = diff.point(lambda v: 255 if v > tolerance else 0).getbbox()
    # Гистограмма быстрее обхода пикселей: считаем всё, что ярче допуска.
    changed = sum(diff.histogram()[tolerance + 1:])
    total = left.width * left.height
    share = changed / total
    verdict = "экран изменился" if share > 0.002 else "экран не изменился"
    out = {"вывод": f"{verdict}: {share * 100:.2f}% пикселей"}
    if box:
        # Доли нативной панели: снимки в qa-walk ужаты вдвое, координаты
        # поэтому делятся на размер самого кадра.
        out["рамка"] = (f"x {box[0] / left.width:.0%}–{box[2] / left.width:.0%}, "
                        f"y {box[1] / left.height:.0%}–{box[3] / left.height:.0%}")
    return out


def log_lines(pattern: str | None, tail: int = 40) -> list[str]:
    lines = DC.read_app_file("docker-api.log").decode("utf-8", "replace").splitlines()
    if pattern:
        rx = re.compile(pattern)
        lines = [l for l in lines if rx.search(l)]
    return [l[:400] for l in lines[-tail:]]


# ------------------------------------------------------------------ прогон

class Run:
    def __init__(self, out: Path) -> None:
        self.out = out
        self.steps: list[dict] = []
        self.failed = 0
        self.shots: list[Path] = []
        self.captures: list[dict] = []
        self.by_label: dict[str, Path] = {}
        self.index = 0

    def capture(self, label: str, with_shot: bool = True, with_a11y: bool = True,
                via: str = "") -> dict:
        self.index += 1
        entry: dict = {"label": label, "t": time.strftime("%H:%M:%S")}
        if via:
            entry["via"] = via
        slug = re.sub(r"[^0-9A-Za-zА-Яа-яЁё_.-]+", "-", label).strip("-")
        base = f"{self.index:02d}-{slug}"
        png = self.out / f"{base}.png" if with_shot else None
        # Снимок и дерево доступности — два разных сервиса устройства: снимаем
        # их параллельно, иначе на каждый кадр уходит два запуска pymobiledevice3.
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            jobs = {}
            if png:
                jobs["shot"] = pool.submit(shot, png)
            if with_a11y:
                jobs["a11y"] = pool.submit(a11y_lines)
            for job in jobs.values():
                job.result()
        if png:
            self.shots.append(png)
            self.by_label[label] = png
            entry["png"] = png.name
        if with_a11y:
            entry["a11y"] = jobs["a11y"].result()
            self.captures.append({"label": label, "png": entry.get("png", ""),
                                  "via": via, "a11y": entry["a11y"]})
        return entry


def parse_route(path: Path) -> list[str]:
    if not path.exists():
        die(f"нет файла маршрута: {path}\nСоздай пример: ./scripts/qa-walk.py demo")
    lines = [l.split("#", 1)[0].strip() for l in path.read_text(encoding="utf-8").splitlines()]
    lines = [l for l in lines if l]
    if not lines:
        die(f"маршрут пустой: {path}")
    return lines


def run_route(route: Path, name: str | None, want_shots: bool, want_sheet: bool) -> int:
    run_name = name or route.stem
    out = QA_DIR / f"{time.strftime('%Y%m%d-%H%M%S')}-{run_name}"
    out.mkdir(parents=True, exist_ok=True)
    r = Run(out)
    lines = parse_route(route)
    started = time.time()
    print(f"маршрут {route} → {out}")

    for lineno, line in enumerate(lines, 1):
        action, _, label = line.partition("->")
        action, label = action.strip(), label.strip()
        parts = shlex.split(action)
        if not parts:
            continue
        cmd, args = parts[0], parts[1:]
        if cmd == "unlock":
            die("код разблокировки в маршрут не пишется: разблокируй телефон "
                "./scripts/devcheck.py unlock \"<код>\" до запуска прохода")
        t0 = time.time()
        entry: dict = {"step": action, "строка": lineno, "t": time.strftime("%H:%M:%S")}
        try:
            if cmd in ("snap", "shot", "a11y"):
                if not args and not label:
                    label = f"{cmd}-{lineno}"
                elif args and not label:
                    label = args[0]
                entry.update(r.capture(label,
                                       with_shot=want_shots and cmd != "a11y",
                                       with_a11y=cmd != "shot",
                                       via="" if cmd != "snap" else "снимок текущего экрана"))
            elif cmd in ("expect", "expect-not", "gone"):
                if not args:
                    raise RuntimeError(f"{cmd} без подстроки")
                require_alive("проверять дерево доступности нельзя")
                needle = args[0]
                if cmd == "gone":
                    # Ожидание исчезновения: среда грузится минуту-две, и
                    # маршрут, начатый раньше, проверял бы «Состояние» на
                    # загружающейся среде — это не провал экрана, а ранний старт.
                    deadline = t0 + (float(args[1]) if len(args) > 1 else 120.0)
                    tree = []
                    while True:
                        tree = a11y_lines()
                        absent = not any(needle.lower() in l.lower() for l in tree)
                        if absent or time.time() >= deadline:
                            break
                        time.sleep(2.0)
                    entry["a11y"] = tree
                    entry["ok"] = absent
                    entry["проверка"] = f"gone «{needle}»"
                else:
                    deadline = t0 + (float(args[1]) if len(args) > 1 else EXPECT_WAIT)
                    tree: list[str] = []
                    while True:
                        tree = a11y_lines()
                        found = any(needle.lower() in l.lower() for l in tree)
                        if (found if cmd == "expect" else True) or time.time() >= deadline:
                            break
                        time.sleep(0.7)  # переход между вкладками — анимация, а не мгновение
                    entry["a11y"] = tree
                    entry["ok"] = found if cmd == "expect" else not found
                    entry["проверка"] = f"{cmd} «{needle}»"
            elif cmd == "tap":
                DC.cmd_tap(args)
            elif cmd in ("swipe", "hold"):
                # Прокрутка и долгое нажатие: core-device принимает координаты
                # 0..65535, а маршрут пишется в долях — как и касания.
                if len(args) < 2:
                    raise RuntimeError(f"{cmd} без координат")
                duration = float(args[4]) if cmd == "swipe" and len(args) > 4 else (1.2 if cmd == "hold" else 0.4)
                if cmd == "swipe" and len(args) < 4:
                    raise RuntimeError("swipe ждёт четыре координаты: откуда и куда")
                points = [float(a) for a in args[:4]] if cmd == "swipe" else None
                if cmd == "hold":
                    x, y = float(args[0]), float(args[1])
                    if len(args) > 2:
                        duration = float(args[2])
                    # Сдвиг на пиксель: `drag` с одним кадром даёт долгое
                    # нажатие, а не прокрутку.
                    points = [x, y, x + 0.001, y]
                raw = [str(int(p * 65535)) for p in (points or [])]
                if not raw:
                    raise RuntimeError(f"{cmd}: координаты не разобраны")
                DC.pmd3("developer", "core-device", "universal-hid-service", "drag",
                        *raw, "--steps", "1" if cmd == "hold" else "24",
                        "--duration", str(duration))
            elif cmd == "press":
                DC.cmd_press(args)
            elif cmd == "type":
                DC.cmd_type(args)
            elif cmd == "key":
                DC.cmd_key(args)
            elif cmd == "launch":
                DC.cmd_launch([])
                require_alive("запуск не дал живого процесса")
            elif cmd == "sleep":
                time.sleep(float(args[0]) if args else 1.0)
            elif cmd in ("api", "api?"):
                if not args:
                    raise RuntimeError(f"{cmd} без пути")
                if cmd == "api?":
                    # Информационная проба: гость может быть намеренно не поднят.
                    # Мёртвый гость стоит ~30 с висящего сокета, поэтому сначала
                    # смотрим на экран: приложение само пишет, что среда грузится.
                    tree = a11y_lines()
                    loading = [l for l in tree if any(m in l for m in GUEST_DOWN_MARKERS)]
                    if loading:
                        entry["заметка"] = f"гость не поднят (по экрану: «{loading[0][:60]}») — проба пропущена"
                    else:
                        try:
                            entry["api"] = api(args[0], tries=1)
                        except Exception as exc:  # noqa: BLE001
                            entry["заметка"] = f"гость не ответил: {exc}".splitlines()[0][:120]
                else:
                    entry["api"] = api(args[0])
            elif cmd == "log":
                pattern = args[args.index("--grep") + 1] if "--grep" in args else None
                entry["log"] = log_lines(pattern)
            elif cmd == "wait-log":
                buf = io.StringIO()
                with contextlib.redirect_stdout(buf):
                    DC.cmd_wait_log(args)
                entry["log"] = [buf.getvalue().strip()]
            else:
                raise RuntimeError(f"неизвестная команда «{cmd}»")
            if label and cmd not in ("snap", "shot", "a11y"):
                entry["after"] = r.capture(label, via=action)
        except Exception as exc:  # noqa: BLE001 — упавший шаг не обрывает маршрут
            entry["error"] = f"{type(exc).__name__}: {exc}".splitlines()[0][:200]
        if entry.get("ok") is False and not entry.get("error"):
            entry["error"] = {"expect": "нет в дереве доступности",
                              "expect-not": "не должно быть, а есть",
                              "gone": "не пропало за отведённое время"}.get(cmd, "проверка не прошла")
        if entry.get("error"):
            r.failed += 1
        entry["сек"] = round(time.time() - t0, 1)
        r.steps.append(entry)
        print(f"  {entry['сек']:>5.1f} с  {action}"
              + (f"  ✗ {entry['error']}" if entry.get("error") else ""))

    total = time.time() - started
    try:
        if want_sheet and r.shots:
            make_sheet(r.shots, out / "sheet.png")
    finally:
        write_index(r, route, total, out / "sheet.png")
    print(f"\nитого {total:.1f} с, шагов {len(r.steps)}, снимков {len(r.shots)}, "
          f"провалов {r.failed}\nразбор: {out / REVIEW_FILE}")
    if (out / "sheet.png").exists():
        print(f"контактный лист: {out / 'sheet.png'}")
    return 1 if r.failed else 0


def make_sheet(shots: list[Path], dest: Path, cols: int = 4) -> None:
    try:
        from PIL import Image, ImageDraw
    except ImportError:
        print("  · PIL нет — контактный лист не собран", file=sys.stderr)
        return
    thumbs = []
    for p in shots:
        im = Image.open(p).convert("RGB")
        thumbs.append((p.stem,
                       im.resize((int(im.width * SHEET_SCALE), int(im.height * SHEET_SCALE)))))
    tw, th = thumbs[0][1].size
    pad, cap = 8, 20
    rows = (len(thumbs) + cols - 1) // cols
    sheet = Image.new("RGB", (cols * (tw + pad) + pad, rows * (th + cap + pad) + pad), "#111111")
    draw = ImageDraw.Draw(sheet)
    for i, (label, im) in enumerate(thumbs):
        x = pad + (i % cols) * (tw + pad)
        y = pad + (i // cols) * (th + cap + pad)
        sheet.paste(im, (x, y))
        draw.text((x + 2, y + th + 3), f"{i + 1}. {label}", fill="#e8e8e8")
    sheet.save(dest, optimize=True)
    print(f"контактный лист: {len(thumbs)} кадров, {dest.stat().st_size // 1024} КБ")


def write_index(r: Run, route: Path, total: float, sheet: Path | None) -> None:
    lines = [
        f"# Прогон по маршруту `{route.name}`",
        "",
        f"Начат {r.steps[0]['t'] if r.steps else '—'}, всего {total:.1f} с, "
        f"шагов {len(r.steps)}, снимков {len(r.shots)}, провалов {r.failed}.",
        "",
        "Этот файл — единственное, что нужно читать при разборе: деревья доступности "
        "уже внутри, снимки — по ссылкам. Разбирай провалы, а не все шаги подряд.",
        "",
    ]
    if sheet and sheet.exists():
        lines += [f"Контактный лист (все кадры одной картинкой): `{sheet.name}`", ""]
    lines += ["| № | шаг | сек | итог | снимок |", "|---|---|---|---|---|"]
    for i, s in enumerate(r.steps, 1):
        png = s.get("png") or (s.get("after") or {}).get("png") or ""
        if s.get("error"):
            verdict = f"FAIL — {s['error']}"
        elif s.get("vision"):
            verdict = f"текст {len(s['vision']['текст'])} симв., {s['vision']['сек']} с"
        elif s.get("diff"):
            verdict = s["diff"]["вывод"]
        elif s.get("ok") is True:
            verdict = "PASS"
        else:
            verdict = "·"
        lines.append(f"| {i} | `{s['step']}` | {s['сек']} | {verdict} | {png} |")
    lines.append("")
    lines.append("**Провалов нет.** Все проверки `expect` прошли: снимки нужны только "
                 "если проверяем визуальное, а не наличие и подпись." if not r.failed else
                 f"**Провалов: {r.failed}.** Ниже — деревья доступности только тех "
                 "шагов, где проверка упала или её не было.")
    lines.append("")

    for i, s in enumerate(r.steps, 1):
        if s.get("ok") is True and not s.get("error"):
            continue  # PASS самодостаточен: дерево не печатаем, чтобы не читать всё
        blocks = []
        if s.get("a11y"):
            blocks.append(("дерево доступности", "\n".join(s["a11y"])))
        after = s.get("after") or {}
        if after.get("a11y"):
            blocks.append((f"дерево доступности после «{after['label']}»", "\n".join(after["a11y"])))
        if s.get("api"):
            blocks.append(("docker API", s["api"]))
        if s.get("log"):
            blocks.append(("журнал", "\n".join(s["log"])))
        if s.get("vision"):
            v = s["vision"]
            blocks.append((f"что видно на кадре (локальная VLM {v['модель']}, {v['сек']} с)",
                           v["текст"]))
        if s.get("diff"):
            blocks.append(("сравнение кадров",
                           "\n".join(f"{k}: {v}" for k, v in s["diff"].items())))
        if s.get("error"):
            blocks.append(("ошибка", s["error"]))
        if s.get("заметка"):
            blocks.append(("заметка", s["заметка"]))
        if not blocks:
            continue
        lines.append(f"## {i}. `{s['step']}`")
        for png in (s.get("png"), after.get("png")):
            if png:
                lines.append(f"\nСнимок: `{png}`")
        lines.append("")
        for title, body in blocks:
            lines += [f"**{title}**", "", "```", body, "```", ""]

    (r.out / REVIEW_FILE).write_text("\n".join(lines), encoding="utf-8")
    (r.out / "run.json").write_text(json.dumps({
        "route": route.name,
        "started": r.steps[0]["t"] if r.steps else "",
        "секунд": round(total, 1),
        "провалов": r.failed,
        "шаги": [{k: s.get(k) for k in ("step", "сек", "ok", "error", "проверка")}
                 for s in r.steps],
        "кадры": r.captures,
    }, ensure_ascii=False, indent=1), encoding="utf-8")


DEMO = """\
# Пример маршрута: карта приложения одним заходом.
# Разблокируй телефон до запуска: ./scripts/devcheck.py unlock "<код>"
launch
snap стартовый-экран
# координаты — доли нативной ориентации; подсмотреть: ./scripts/devcheck.py find-color
tap 0.125 0.945 -> вкладка-контейнеры
expect "Контейнеры, Button"
tap 0.375 0.945 -> вкладка-образы
expect "Образы, Button"
api /containers/json -> контейнеры-по-API
press home -> в-фоне
launch
"""


def main() -> int:
    ap = argparse.ArgumentParser(description="Пакетный захват доказательств с iPhone по маршруту")
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("run", help="пройти маршрут")
    r.add_argument("route", type=Path)
    r.add_argument("--name", help="имя каталога прогона")
    r.add_argument("--no-shots", action="store_true", help="не делать снимки вовсе")
    r.add_argument("--sheet", action="store_true", help="собрать контактный лист")
    sub.add_parser("demo", help="напечатать пример маршрута")
    args = ap.parse_args()
    if args.cmd == "demo":
        print(DEMO)
        return 0
    # Проход трогает телефон на каждом шаге: снимки, тапы, дерево доступности.
    require_device_ok("scripts/qa-walk.py", sys.argv[1:])
    rc = claim_guard()
    if rc:
        return rc
    return run_route(args.route, args.name, not args.no_shots, args.sheet)


def claim_guard() -> int:
    """Право на устройство обязательно: второй прогон на том же телефоне врёт.

    Аренда берётся заранее — `./scripts/device-claim.sh acquire`. Здесь только
    проверка: `guard` отвечает кодом 2, если право у другой карточки или не взято.
    `STEAD_DEVICE_CLAIM=off` оставлен для разбора старых прогонов без устройства.
    """
    if os.environ.get("STEAD_DEVICE_CLAIM", "").lower() in {"off", "0", "false"}:
        return 0
    claim = Path(__file__).with_name("device-claim.sh")
    if not claim.is_file():
        return 0
    done = subprocess.run([str(claim), "guard"], capture_output=True, text=True)
    if done.returncode == 0:
        return 0
    sys.stderr.write(done.stderr or "право на устройство не взято\n")
    sys.stderr.write(
        "Сначала ./scripts/device-claim.sh acquire --note \"<что гоняю>\", "
        "в конце — release и `press lock`.\n"
    )
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
