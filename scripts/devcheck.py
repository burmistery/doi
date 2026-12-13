#!/usr/bin/env python3
"""Пульт для проверки Stead на живом iPhone по USB.

Ни Mac, ни WebDriverAgent, ни root не нужны: всё идёт через pymobiledevice3 и
сервисы CoreDevice (screen-capture, hid, universal-hid-service), которые есть
на iOS 17+ в режиме разработчика.

    ./scripts/devcheck.py doctor            что готово, что нет
    ./scripts/devcheck.py shot [файл]       снимок экрана (PNG)
    ./scripts/devcheck.py tap 0.5 0.35      касание, координаты 0..1 от панели
    ./scripts/devcheck.py press home        аппаратная кнопка
    ./scripts/devcheck.py type "nginx"      ввод текста (раскладка телефона!)
    ./scripts/devcheck.py key backspace 3   служебные клавиши
    ./scripts/devcheck.py unlock "1234"     разбудить телефон и ввести код разблокировки
    ./scripts/devcheck.py find-color #34c759   где на экране кнопка такого цвета
    ./scripts/devcheck.py a11y              дерево доступности (что за элементы)
    ./scripts/devcheck.py log --grep POST   журнал запросов приложения к Docker API
    ./scripts/devcheck.py wait-log RE       ждать строку в журнале (таймаут 90 с)
    ./scripts/devcheck.py api /containers/json   правда от dockerd внутри гостя
    ./scripts/devcheck.py launch | pid | kill
    ./scripts/devcheck.py backup [файл]     снимок диска данных (только занятые блоки)

Переменные: STEAD_BUNDLE (bundle id на устройстве), PMD3 (путь к
pymobiledevice3), STEAD_GUEST_PORT (порт Docker API в гостя, 23750).
"""

from __future__ import annotations

import json
import os
import re
import shutil
import socket
import subprocess
import sys
import time
import urllib.request
from pathlib import Path
from typing import Callable, NoReturn

ROOT = Path(__file__).resolve().parent.parent
PMD3 = Path(os.environ.get("PMD3", str(Path.home() / ".local/pymd3/bin/pymobiledevice3")))
BUNDLE = os.environ.get("STEAD_BUNDLE", "XTL-GNWR3RGYB2.dev.stead.app")
GUEST_API_PORT = int(os.environ.get("STEAD_GUEST_PORT", "23750"))
GUEST_DIR = "Library/Application Support/Guest"
NOISE = re.compile(r"INFO Trying again")
SHOTS = ROOT / "dist/shots"
SNAPSHOTS = ROOT / "dist/backups"


def die(msg: str) -> "NoReturn":
    print(f"ОШИБКА: {msg}", file=sys.stderr)
    raise SystemExit(1)


def pmd3(*args: str, check: bool = True) -> subprocess.CompletedProcess:
    if not PMD3.exists():
        die(f"нет pymobiledevice3: {PMD3} (pip install pymobiledevice3 в ~/.local/pymd3)")
    proc = subprocess.run([str(PMD3), *args], capture_output=True, text=True)
    if check and proc.returncode != 0:
        err = "\n".join(l for l in proc.stderr.splitlines() if not NOISE.search(l)).strip()
        die(f"{' '.join(args[:3])}: {err or proc.stdout.strip()}")
    return proc


def out_lines(proc: subprocess.CompletedProcess) -> list[str]:
    text = proc.stdout + "\n" + proc.stderr
    return [l for l in text.splitlines() if l.strip() and not NOISE.search(l)]


def device() -> dict:
    proc = pmd3("--no-color", "usbmux", "list")
    try:
        devices = json.loads(proc.stdout)
    except json.JSONDecodeError:
        devices = []
    if not devices:
        die("телефон не виден по USB: разблокируй, подключи кабель, systemctl start usbmuxd")
    return devices[0]


def cmd_doctor(_args: list[str]) -> int:
    ok = True
    dev = device()
    print(f"  ✓ устройство {dev['DeviceName']} (iOS {dev['ProductVersion']}, {dev['ConnectionType']})")
    mounted = out_lines(pmd3("mounter", "list", check=False))
    if any("Version" in l for l in mounted):
        print("  ✓ Developer Disk Image смонтирован")
    else:
        print("  ✗ DDI не смонтирован — pymobiledevice3 mounter auto-mount")
        ok = False
    apps = pmd3("apps", "list", check=False)
    if BUNDLE in apps.stdout or f"XTL-GNWR3RGYB2.{BUNDLE}" in apps.stdout:
        print(f"  ✓ приложение установлено ({BUNDLE})")
    else:
        print(f"  ✗ приложение не установлено ({BUNDLE}) — ./scripts/deploy-signed.sh")
        ok = False
    pid_text = out_lines(pmd3("developer", "dvt", "process-id-for-bundle-id", BUNDLE, check=False))
    pid = pid_text[-1].strip() if pid_text else "0"
    print(f"  {'✓' if pid not in ('', '0') else '·'} приложение {'работает, pid ' + pid if pid not in ('', '0') else 'не запущено'}")
    return 0 if ok else 1


def cmd_shot(args: list[str]) -> int:
    dest = Path(args[0]) if args else SHOTS / time.strftime("dev-%H%M%S.png")
    dest.parent.mkdir(parents=True, exist_ok=True)
    pmd3("developer", "core-device", "screen-capture", "screenshot", str(dest))
    size = dest.stat().st_size
    print(str(dest))
    print(f"  {size // 1024} КБ", file=sys.stderr)
    return 0


def cmd_tap(args: list[str]) -> int:
    if len(args) < 2:
        die("нужны координаты: tap 0.5 0.35 (0..1 от панели, нативная ориентация)")
    x, y = args[0], args[1]
    extra = args[2:]
    pmd3("developer", "core-device", "hid", "tap", x, y, *extra)
    return 0


def cmd_press(args: list[str]) -> int:
    if not args:
        die("нужна кнопка: home | lock | volumeup | volumedown")
    pmd3("developer", "core-device", "hid", "button", args[0])
    return 0


def cmd_type(args: list[str]) -> int:
    if not args:
        die("нужен текст")
    # Ввод идёт физическими кодами клавиш: при русской раскладке на телефоне
    # латинский текст превратится в кириллицу (nginx -> тпштч).
    pmd3("developer", "core-device", "universal-hid-service", "type", args[0])
    return 0


def cmd_key(args: list[str]) -> int:
    if not args:
        die("нужна клавиша: backspace | enter | escape | tab | left | right | up | down")
    extra = args[1:]
    if extra:
        extra = ["--count", extra[0], "--inter-delay", "0.2"]
    pmd3("developer", "core-device", "universal-hid-service", "key", args[0], *extra)
    return 0


UNLOCK_DELAYS = ("--inter-delay", "0.1", "--char-delay", "0.06")


def _passcode_field_visible() -> bool | None:
    """Видно ли на экране поле ввода кода: ряд ровных светлых колец.

    None — посчитать нечем (нет Pillow), тогда команда не гадает, а просит снимок.
    """
    shot = SHOTS / "unlock-probe.png"
    shot.parent.mkdir(parents=True, exist_ok=True)
    pmd3("developer", "core-device", "screen-capture", "screenshot", str(shot))
    try:
        from PIL import Image
    except ImportError:  # pragma: no cover
        return None
    image = Image.open(shot).convert("L")
    width, height = image.size
    data = image.tobytes()
    left, right = int(width * 0.15), int(width * 0.85)
    for y in range(int(height * 0.15), int(height * 0.6), 2):
        row = y * width
        runs: list[tuple[int, int]] = []
        start = -1
        for x in range(left, right):
            bright = data[row + x] > 190
            if bright and start < 0:
                start = x
            elif not bright and start >= 0:
                runs.append((start, x - start))
                start = -1
        if start >= 0:
            runs.append((start, right - start))
        rings = [r for r in runs if 6 <= r[1] <= max(8, int(width * 0.035))]
        if 4 <= len(rings) <= 8:
            xs = [r[0] for r in rings]
            gaps = [xs[i + 1] - xs[i] for i in range(len(xs) - 1)]
            if gaps and max(gaps) - min(gaps) <= 8 and width * 0.05 <= gaps[0] <= width * 0.12:
                return True
    return False


def cmd_unlock(args: list[str]) -> int:
    """Разбудить телефон и ввести код разблокировки.

    Пакет цифр без задержки теряет нажатия: клавиатура кода ещё доезжает, а
    первое нажатие уходит в анимацию. Поэтому команда сама поднимает клавиатуру,
    выжидает и печатает цифры с задержкой 0.1 с — на этом сценарий разблокировки
    воспроизводился стабильно.
    """
    if not args:
        die('нужен код разблокировки: unlock "1234"')
    code = args[0].strip()
    if not code.isdigit():
        die("код состоит только из цифр")
    # 1. Экран мог быть выключен — будим и ждём, пока покажется локскрин.
    pmd3("developer", "core-device", "hid", "button", "lock")
    time.sleep(1.5)
    # 2. Delete на пустом поле поднимает клавиатуру кода и ничего не стирает.
    pmd3("developer", "core-device", "universal-hid-service", "key", "backspace")
    time.sleep(2.0)
    if _passcode_field_visible() is False:
        # Нажатие ушло в спящий экран — повторяем будильник и клавиатуру.
        pmd3("developer", "core-device", "hid", "button", "lock")
        time.sleep(1.5)
        pmd3("developer", "core-device", "universal-hid-service", "key", "backspace")
        time.sleep(2.0)
    # 3. Все цифры одним вызовом: 0.1 с между цифрами, 0.06 с на нажатие.
    pmd3("developer", "core-device", "universal-hid-service", "type", code, *UNLOCK_DELAYS)
    time.sleep(2.0)
    visible = _passcode_field_visible()
    if visible is False:
        print("разблокировано")
        return 0
    if visible is None:
        print("код отправлен, но проверить экран нечем (нет Pillow) — сделай shot")
        return 0
    print(
        "поле ввода кода всё ещё на экране: цифры могли не доехать. "
        "Повтори unlock; если не помогает — key backspace 4 и ввод заново",
        file=sys.stderr,
    )
    return 1


def cmd_a11y(_args: list[str]) -> int:
    proc = pmd3("developer", "accessibility", "list-items", check=False)
    raw = proc.stdout.strip()
    try:
        items = json.loads(raw)
    except json.JSONDecodeError:
        print(raw[:2000])
        return 0
    for item in items:
        caption = item.get("caption", "")
        if caption:
            print(caption)
    return 0


def read_app_file(rel: str) -> bytes:
    proc = pmd3(
        "developer", "core-device", "read-file", "appDataContainer", f"{GUEST_DIR}/{rel}",
        "--identifier", BUNDLE,
    )
    return proc.stdout.encode("utf-8", "surrogateescape")


def cmd_log(args: list[str]) -> int:
    tail = 40
    pattern = None
    it = iter(args)
    for arg in it:
        if arg == "--tail":
            tail = int(next(it))
        elif arg == "--grep":
            pattern = re.compile(next(it))
    lines = read_app_file("docker-api.log").decode("utf-8", "replace").splitlines()
    if pattern:
        lines = [l for l in lines if pattern.search(l)]
    for line in lines[-tail:]:
        print(line[:400])
    return 0


def cmd_wait_log(args: list[str]) -> int:
    if not args:
        die("нужно регулярное выражение: wait-log 'POST /containers/.*/start'")
    pattern = re.compile(args[0])
    timeout = float(args[1]) if len(args) > 1 else 90.0
    deadline = time.time() + timeout
    seen = 0
    while time.time() < deadline:
        lines = read_app_file("docker-api.log").decode("utf-8", "replace").splitlines()
        for line in lines[seen:]:
            if pattern.search(line):
                print(line[:400])
                return 0
        seen = len(lines)
        time.sleep(2)
    die(f"за {timeout:.0f} с в журнале не появилось /{pattern.pattern}/")
    return 1


def free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def _port_open(port: int, timeout: float = 0.2) -> bool:
    with socket.socket() as s:
        s.settimeout(timeout)
        return s.connect_ex(("127.0.0.1", port)) == 0


def cmd_api(args: list[str]) -> int:
    if not args:
        die("нужен путь Docker API: api /containers/json?all=1")
    path = args[0] if args[0].startswith("/") else "/" + args[0]
    method = "GET"
    body = None
    rest = iter(args[1:])
    for arg in rest:
        if arg == "--method":
            method = next(rest).upper()
        elif arg == "--body":
            body = next(rest).encode()
    port = free_port()
    forward = subprocess.Popen(
        [str(PMD3), "usbmux", "forward", str(port), str(GUEST_API_PORT)],
        stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True,
    )
    try:
        for _ in range(50):
            if _port_open(port):
                break
            time.sleep(0.2)
        else:
            die("не удалось поднять проброс порта к гостю (usbmux forward)")
        request = urllib.request.Request(
            f"http://127.0.0.1:{port}{path}", method=method, data=body,
            headers={"Content-Type": "application/json"},
        )
        with urllib.request.urlopen(request, timeout=float(os.environ.get("STEAD_API_TIMEOUT", "30"))) as response:
            data = response.read().decode("utf-8", "replace")
    finally:
        forward.terminate()
        try:
            forward.wait(timeout=3)
        except subprocess.TimeoutExpired:
            forward.kill()
    try:
        print(json.dumps(json.loads(data), ensure_ascii=False, indent=2))
    except json.JSONDecodeError:
        print(data)
    return 0


def _color_predicate(spec: str) -> tuple[str, "Callable[[int, int, int], bool]"]:
    """Предикат по цвету: имя (green/red/blue/orange) или #rrggbb.

    Именем пользуемся для кнопок: точный оттенок зависит от темы и от того, как
    SwiftUI смешивает цвет, поэтому «зелёное» ловим по соотношению каналов.
    """
    names = {
        "green": lambda r, g, b: g > 100 and g > r + 40 and g > b + 30,
        "red": lambda r, g, b: r > 120 and r > g + 60 and r > b + 40,
        "blue": lambda r, g, b: b > 120 and b > r + 40 and b > g + 20,
        "orange": lambda r, g, b: r > 150 and 80 < g < 190 and b < 110 and r > b + 80,
        "yellow": lambda r, g, b: r > 150 and g > 150 and b < 120,
    }
    if spec.lower() in names:
        return spec.lower(), names[spec.lower()]
    hexcolor = spec.lstrip("#")
    if len(hexcolor) != 6:
        die(f"цвет задаётся как green/red/blue/orange/#rrggbb, а не {spec}")
    target = (int(hexcolor[0:2], 16), int(hexcolor[2:4], 16), int(hexcolor[4:6], 16))
    return "#" + hexcolor.lower(), (
        lambda r, g, b: abs(r - target[0]) <= 34 and abs(g - target[1]) <= 34 and abs(b - target[2]) <= 34
    )


def cmd_find_color(args: list[str]) -> int:
    if not args:
        die("нужен цвет: find-color green | red | '#34c759'")
    name, matches = _color_predicate(args[0])
    shot = SHOTS / "probe.png"
    shot.parent.mkdir(parents=True, exist_ok=True)
    pmd3("developer", "core-device", "screen-capture", "screenshot", str(shot))

    try:
        from PIL import Image
    except ImportError:  # pragma: no cover
        die("нужен Pillow: python3 -m pip install --user pillow")

    image = Image.open(shot).convert("RGB")
    width, height = image.size
    points: list[tuple[int, int]] = []
    for y in range(0, height, 3):
        for x in range(0, width, 3):
            pixel = image.getpixel((x, y))
            if matches(int(pixel[0]), int(pixel[1]), int(pixel[2])):
                points.append((x, y))
    if not points:
        print(f"цвет {name} не найден на экране {width}x{height}", file=sys.stderr)
        return 1

    # Склеиваем точки в пятна: кнопки на экране далеко друг от друга.
    spots: list[list[tuple[int, int]]] = []
    for point in points:
        for spot in spots:
            if any(abs(point[0] - px) < 90 and abs(point[1] - py) < 90 for px, py in spot[:40]):
                spot.append(point)
                break
        else:
            spots.append([point])

    for spot in sorted(spots, key=lambda s: -len(s)):
        xs = [p[0] for p in spot]
        ys = [p[1] for p in spot]
        cx = (min(xs) + max(xs)) / 2 / width
        cy = (min(ys) + max(ys)) / 2 / height
        print(f"центр {cx:.4f} {cy:.4f}  точек {len(spot)}  "
              f"bbox {min(xs)}..{max(xs)} x {min(ys)}..{max(ys)}")
    return 0


def cmd_launch(_args: list[str]) -> int:
    pmd3("developer", "dvt", "launch", BUNDLE)
    for _ in range(40):
        pid = current_pid()
        if pid:
            print(f"запущено, pid {pid}")
            return 0
        time.sleep(1)
    die("приложение не поднялось — смотри ./scripts/ios.sh crashes")
    return 1


def current_pid() -> str:
    lines = out_lines(pmd3("developer", "dvt", "process-id-for-bundle-id", BUNDLE, check=False))
    pid = lines[-1].strip() if lines else "0"
    return pid if pid not in ("", "0") else ""


def cmd_pid(_args: list[str]) -> int:
    print(current_pid() or "0")
    return 0


def cmd_kill(_args: list[str]) -> int:
    pid = current_pid()
    if not pid:
        print("не запущено")
        return 0
    pmd3("developer", "dvt", "kill", pid)
    print(f"убит pid {pid}")
    return 0


def cmd_backup(args: list[str]) -> int:
    """Снимок диска данных: снимает занятые блоки, не 64 ГиБ.

    Сама работа — в guest-snapshot.py: ей нужен pymobiledevice3 как библиотека
    (поблочное чтение по смещениям), а он стоит в venv рядом с PMD3. Поэтому
    запускаем его тем интерпретатором, а не своим.
    """
    python = PMD3.parent / "python"
    if not python.exists():
        die(f"нет интерпретатора pymobiledevice3: {python} (жду рядом с {PMD3})")
    script = ROOT / "scripts" / "guest-snapshot.py"
    if not script.exists():
        die(f"нет {script}")
    dest = Path(args[0]).expanduser() if args else SNAPSHOTS / time.strftime("%Y-%m-%d-%H%M%S") / "docker-data.img"
    print(f"==> снимок диска данных в {dest}", flush=True)
    proc = subprocess.run([str(python), str(script), str(dest), *args[1:]])
    return proc.returncode


COMMANDS = {
    "doctor": cmd_doctor,
    "shot": cmd_shot,
    "screenshot": cmd_shot,
    "tap": cmd_tap,
    "press": cmd_press,
    "type": cmd_type,
    "key": cmd_key,
    "a11y": cmd_a11y,
    "log": cmd_log,
    "wait-log": cmd_wait_log,
    "api": cmd_api,
    "find-color": cmd_find_color,
    "launch": cmd_launch,
    "pid": cmd_pid,
    "kill": cmd_kill,
    "unlock": cmd_unlock,
    "backup": cmd_backup,
}


def main() -> int:
    if len(sys.argv) < 2 or sys.argv[1] in ("-h", "--help", "help"):
        print(__doc__)
        return 0
    command = COMMANDS.get(sys.argv[1])
    if command is None:
        die(f"неизвестная команда {sys.argv[1]}; есть: {', '.join(sorted(COMMANDS))}")
    return command(sys.argv[2:])


if __name__ == "__main__":
    raise SystemExit(main())
