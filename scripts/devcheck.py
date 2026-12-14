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
    ./scripts/devcheck.py unlock "1234"     разбудить и ввести код (или STEAD_PASSCODE=1234);
                                            --dry-run — только показать состояние, --verify — ещё и яркость,
                                            --state — одно слово состояния для скриптов
    ./scripts/devcheck.py state             что сейчас на экране: поле кода / Use Passcode / погашен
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

sys.path.insert(0, str(Path(__file__).resolve().parent))
from device_gate import require_device_ok  # noqa: E402  — режим устройства: off/allow/auto


def die(msg: str) -> "NoReturn":
    print(f"ОШИБКА: {msg}", file=sys.stderr)
    raise SystemExit(1)


def pmd3(*args: str, check: bool = True) -> subprocess.CompletedProcess:
    # Дверь к телефону одна на все вызовы pymobiledevice3: библиотекой (qa-walk)
    # и своим main() этот модуль тоже пользуются, гейт нужен в самом низу.
    require_device_ok("scripts/devcheck.py", list(args))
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


def _require_raw_hid_permission(what: str) -> None:
    """Ручной ввод с клавиатуры — только через ./scripts/unlock-phone.sh.

    Правило словами боты нарушают, а отказ в коде — нет. Через обёртку печать
    идёт с STEAD_ALLOW_RAW_HID=1: там бюджет попыток, блокировка от второй
    разблокировки и проверка состояния до нажатий. Прямой вызов `type`/`key` из
    шелла — это и есть «плохо разблокировал»: цифры уходят в чужое поле, попытки
    сгорают, следов нет.
    """
    if os.environ.get("STEAD_ALLOW_RAW_HID") == "1":
        return
    die(f"{what}: ручной ввод с устройства выключен. Разблокировка — "
        "./scripts/unlock-phone.sh (сначала --dry-run), шаги прогона — маршрутом "
        "qa-walk. Нужен осознанный обход — STEAD_ALLOW_RAW_HID=1 в окружении.")


def cmd_type(args: list[str]) -> int:
    _require_raw_hid_permission("type")
    if not args:
        die("нужен текст")
    # Ввод идёт физическими кодами клавиш: при русской раскладке на телефоне
    # латинский текст превратится в кириллицу (nginx -> тпштч).
    pmd3("developer", "core-device", "universal-hid-service", "type", args[0])
    return 0


def cmd_key(args: list[str]) -> int:
    _require_raw_hid_permission("key")
    if not args:
        die("нужна клавиша: backspace | enter | escape | tab | left | right | up | down")
    extra = args[1:]
    if extra:
        extra = ["--count", extra[0], "--inter-delay", "0.2"]
    pmd3("developer", "core-device", "universal-hid-service", "key", args[0], *extra)
    return 0


UNLOCK_DELAYS = ("--inter-delay", "0.1", "--char-delay", "0.06")
PMD3_PYTHON = Path(os.environ.get("PMD3_PYTHON", str(PMD3.parent / "python")))
WIPE_ATTEMPTS = 10  # «Стирать данные» в iOS стирает телефон после 10 неудачных попыток
A11Y_STATE = ROOT / "scripts/a11y-state.py"
SWIPE_UP = (32768, 60000, 32768, 28000)


def _error_state(reason: str) -> dict:
    """Состояние «прочитать не удалось» — с причиной словами, а не traceback."""
    return {"state": "error", "error": reason, "locked": None, "captions": [],
            "entered": None, "wrong_code": False, "emergency": False, "total_digits": None,
            "attempts_left": None, "attempts_failed": None}


def screen_state() -> dict:
    """Состояние локскрина по дереву доступности.

    Рамок элементов сервис на iOS 27 не отдаёт (`AXFrame` = null), поэтому
    координаты для касаний из дерева не берутся. Зато подписи отдаются целиком:
    «Passcode field, 0 of 4 values entered», «1, Plays Sound, Keyboard Key»,
    «Use Passcode». По ним и выбирается ветка — по факту, а не по предположению.
    """
    require_device_ok("scripts/devcheck.py", ["a11y-state"])
    try:
        proc = subprocess.run(
            [str(PMD3_PYTHON), str(A11Y_STATE)], capture_output=True, text=True, timeout=120
        )
    except subprocess.TimeoutExpired:
        return _error_state("чтение экрана не ответило за 120 с — телефон занят или отключён")
    except OSError as exc:
        return _error_state(f"не удалось запустить чтение экрана: {exc.strerror or exc}")
    for line in reversed(proc.stdout.strip().splitlines()):
        line = line.strip()
        if line.startswith("{"):
            try:
                return json.loads(line)
            except json.JSONDecodeError:
                continue
    tail = (proc.stderr or proc.stdout).strip().splitlines()[-1:] or ["нет ответа"]
    return _error_state(tail[0][:300])


def _wait_state(predicate, timeout: float, interval: float = 0.4) -> dict:
    """Ждать состояние, опрашивая его, а не паузой на глаз.

    Одно чтение состояния — 2,6–3,0 с, поэтому лишняя фиксированная пауза в 1,5 с
    почти всегда тратится зря: экран успевает ожить быстрее. Опрос возвращается
    сразу, как только условие выполнено, и упирается в timeout, если нет.
    """
    deadline = time.time() + timeout
    state = screen_state()
    while time.time() < deadline:
        if predicate(state):
            return state
        time.sleep(interval)
        state = screen_state()
    return state


def _wake() -> None:
    pmd3("developer", "core-device", "hid", "button", "lock")


def _key(name: str) -> None:
    pmd3("developer", "core-device", "universal-hid-service", "key", name)


def _swipe_up() -> None:
    x1, y1, x2, y2 = SWIPE_UP
    pmd3("developer", "core-device", "universal-hid-service", "drag",
         str(x1), str(y1), str(x2), str(y2), "--steps", "20", "--duration", "0.4")


def _brightness() -> float | None:
    """Средняя яркость свежего снимка: 0 — экран погашен."""
    shot = SHOTS / "unlock-probe.png"
    shot.parent.mkdir(parents=True, exist_ok=True)
    pmd3("developer", "core-device", "screen-capture", "screenshot", str(shot))
    try:
        from PIL import Image
    except ImportError:  # pragma: no cover
        return None
    image = Image.open(shot).convert("L")
    return sum(image.tobytes()) / max(1, len(image.tobytes()))


def _to_keypad(state: dict) -> dict:
    """Довести экран до клавиатуры кода: по одному действию, с проверкой после каждого.

    Ни одного касания по координатам: рамок в дереве нет, а «ткнуть в центр» —
    это шанс попасть в «Экстренный вызов». Поэтому только безопасные действия:
    Delete железной клавиатурой (поднимает поле кода, ничего не стирая), свайп
    вверх, кнопка Home.
    """
    actions = (("key", "backspace"), ("swipe", ""), ("press", "home"), ("key", "backspace"))
    for kind, arg in actions:
        if state["state"] == "keypad":
            return state
        if state["state"] == "unlocked":
            return state
        if kind == "key":
            _key(arg)
        elif kind == "swipe":
            _swipe_up()
        else:
            pmd3("developer", "core-device", "hid", "button", "home")
        time.sleep(1.5)
        state = screen_state()
    return state


def _attempts_left(state: dict) -> int | None:
    """Сколько попыток осталось до стирания — по худшей из двух надписей.

    Локскрин говорит либо «осталось N попыток», либо «N Failed Passcode Attempts»
    (это счётчик уже сожжённых, а не остаток). Второе число нельзя читать как
    остаток: 5 неудач при пороге 10 — это 5 оставшихся, а не 5 из 5. Поэтому
    остаток считается из обоих полей, и берётся меньший: ошибиться в сторону
    «ещё можно» здесь стоит данных на телефоне.
    """
    known = [state.get("attempts_left")]
    failed = state.get("attempts_failed")
    if failed is not None:
        known.append(max(0, WIPE_ATTEMPTS - failed))
    known = [value for value in known if value is not None]
    return min(known) if known else None


def _unlock_once(code: str, verify: bool = False) -> str | None:
    """Одна полная попытка. None — разблокировано, иначе причина отказа.

    Дорогое здесь — не нажатия, а чтения состояния: каждое ~2,6–3,0 с (замер
    13.12.2026). Поэтому ожидания адаптивные (опрос вместо фиксированных пауз), а
    промежуточное чтение после первых цифр убрано: если цифры доехали не все,
    поле не заполнено и iOS код не отправляет — попытка не сгорает, так что
    проверять это отдельным чтением незачем. Одно чтение осталось на входе и одно
    на результат.
    """
    state = screen_state()
    if state["state"] == "off":  # только погашенный экран: на «error» кнопка lock
        _wake()                  # перевернула бы включённый экран в заблокированный
        state = _wait_state(lambda s: s["state"] not in ("off",), timeout=4.0)
    if state["state"] == "unlocked":
        return None
    if state["state"] in ("off", "error"):
        return "screen_off" if state["state"] == "off" else "a11y_error"
    state = _to_keypad(state)
    if state["state"] == "unlocked":
        return None
    if state["state"] != "keypad":
        return "passcode_prompt" if state["state"] in ("passcode", "biometric") else "no_keypad"
    # Поле уже с частью цифр — печатать поверх нельзя: уйдёт не тот код.
    if state["entered"]:
        _key("backspace")
        state = _wait_state(lambda s: not s.get("entered"), timeout=3.0)
        if state["state"] != "keypad" or state.get("entered"):
            return "field_dirty"
    left = _attempts_left(state)
    if left is not None and left <= 2:
        print(f"unlock: осталось {left} попытки до стирания — код не ввожу, "
              "нужен человек", file=sys.stderr)
        return "attempts_low"
    total = state["total_digits"]
    if total and len(code) != total:
        print(f"unlock: код из {len(code)} цифр, а локскрин ждёт {total} — не ввожу, "
              "попытка не сгорела", file=sys.stderr)
        return "code_length"
    # Весь код одной сессией HID: последняя цифра отправляет поле. Недоехавшие
    # цифры оставляют поле незаполненным — это не сжигает попытку, поэтому
    # отдельное чтение между цифрами не нужно.
    pmd3("developer", "core-device", "universal-hid-service", "type", code, *UNLOCK_DELAYS)
    after = _wait_state(lambda s: s["state"] != "keypad" or s.get("wrong_code"), timeout=6.0)
    if after["state"] == "unlocked":
        if not verify:
            return None
        brightness = _brightness()
        return None if (brightness is None or brightness > 8) else "screen_off"
    if after.get("wrong_code"):
        return "wrong_code"
    if after["state"] in ("off", "error"):
        return "screen_off"
    if after["state"] == "keypad" and after.get("entered") is not None:
        print(f"unlock: доехало {after['entered']} из {total or len(code)} цифр — поле не "
              "отправлено, попытка не сгорела", file=sys.stderr)
        return "digits_lost"
    return "no_keypad"


def cmd_unlock(args: list[str]) -> int:
    """Разбудить телефон и ввести код разблокировки.

    Состояние локскрина сначала читается деревом доступности, и ветка выбирается
    по факту: поле кода есть — вводим; видна только кнопка «Use Passcode» —
    поднимаем клавиатуру железным Delete и проверяем снова; экран погашен —
    будим. После ввода результат проверяется ещё раз: «ок» без разблокированного
    экрана не печатается, неудача всегда даёт ненулевой код и причину.

    Неверный код не повторяется: попытки на телефоне считаются, и при включённом
    «Стирать данные» перебор стирает телефон.
    """
    verify = "--verify" in args
    dry = "--dry-run" in args
    state_only = "--state" in args
    code = "".join(a for a in args if a not in ("--verify", "--dry-run", "--state")).strip()
    if not code:
        code = os.environ.get("STEAD_PASSCODE", "").strip()
    if state_only:
        # Машинный контракт: stdout — одно слово состояния и ничего больше.
        # Вызывающий код (./scripts/unlock-phone.sh) не парсит прозу. Ни одного
        # нажатия: это чтение дерева доступности и всё.
        state = screen_state()
        token = state.get("state") or "error"
        if token == "error":
            print(f"unlock: состояние экрана не прочитано — "
                  f"{state.get('error') or 'телефон не отвечает'}", file=sys.stderr)
            print("  ни одного нажатия не сделано", file=sys.stderr)
            return 1
        print(token)
        left = _attempts_left(state)
        detail = f"unlock: состояние {token}"
        if state.get("entered") is not None and state.get("total_digits"):
            detail += f", введено {state['entered']} из {state['total_digits']}"
        if left is not None:
            detail += f", до стирания {left}"
        print(detail, file=sys.stderr)
        return 0
    if dry:
        # Ни одного нажатия: только сказать, что видно и что было бы сделано.
        state = screen_state()
        plan = {"unlocked": "ничего: экран уже разблокирован",
                "keypad": f"ввёл бы код из {len(code)} цифр" if code else "нужен код",
                "passcode": "поднял бы клавиатуру (key backspace) и ввёл код",
                "swipe": "смахнул бы вверх, затем код",
                "biometric": "нужен Face ID или «Use Passcode», код сам не введётся",
                "off": "разбудил бы экран, затем код",
                "error": "дерево не снялось — нажатий не будет"}.get(state["state"], "непонятно")
        print(f"dry-run: state={state['state']} locked={state.get('locked')} "
              f"entered={state.get('entered')} total={state.get('total_digits')} "
              f"попытки: осталось={state.get('attempts_left')} "
              f"неудач={state.get('attempts_failed')} → до стирания {_attempts_left(state)} "
              f"| {plan}")
        print(f"  подписи: {', '.join(state.get('captions', [])[:6])}")
        return 0 if state["state"] != "error" else 1
    if not code:
        die('нужен код разблокировки: unlock "1234" или STEAD_PASSCODE=1234')
    if not code.isdigit():
        die("код состоит только из цифр")
    reason = "no_keypad"
    # Неверный код не повторяется ни при каких условиях: попытки считает телефон.
    # На прочие сбои — максимум две попытки, а не три.
    try:
        for attempt in range(1, 3):
            reason = _unlock_once(code, verify=verify)
            if reason is None:
                print("разблокировано")
                return 0
            if reason in ("wrong_code", "code_length", "attempts_low"):
                break
            if attempt < 2 and reason != "digits_lost":
                time.sleep(1.0)
    except (KeyboardInterrupt, SystemExit):
        raise  # die() уже напечатал причину словами; Ctrl-C — не наша ошибка
    except Exception as exc:  # noqa: BLE001 — traceback человеку не помогает
        print(f"unlock: разблокировка сорвалась — {type(exc).__name__}: {exc}", file=sys.stderr)
        print("  повторов не делать, попытку мог сжечь только телефон", file=sys.stderr)
        return 1
    print(f"unlock: fail, reason={reason}", file=sys.stderr)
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
    require_device_ok("scripts/devcheck.py", ["backup"])
    print(f"==> снимок диска данных в {dest}", flush=True)
    proc = subprocess.run([str(python), str(script), str(dest), *args[1:]])
    return proc.returncode


def cmd_state(_args: list[str]) -> int:
    """Что сейчас на экране — по дереву доступности, без догадок."""
    state = screen_state()
    print(json.dumps({key: state.get(key) for key in (
        "state", "locked", "entered", "total_digits", "wrong_code", "emergency", "error")},
        ensure_ascii=False))
    for caption in state.get("captions") or []:
        print(f"  {caption[:140]}")
    return 0 if state.get("state") != "error" else 1


COMMANDS = {
    "doctor": cmd_doctor,
    "shot": cmd_shot,
    "screenshot": cmd_shot,
    "tap": cmd_tap,
    "press": cmd_press,
    "type": cmd_type,
    "key": cmd_key,
    "a11y": cmd_a11y,
    "state": cmd_state,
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
    # Дверь к телефону: режим из ~/.hermes/stead-device-mode (off по умолчанию).
    # Отказ — до разбора команды, чтобы ни одна подкоманда не проскочила.
    require_device_ok("scripts/devcheck.py", sys.argv[1:])
    command = COMMANDS.get(sys.argv[1])
    if command is None:
        die(f"неизвестная команда {sys.argv[1]}; есть: {', '.join(sorted(COMMANDS))}")
    return command(sys.argv[2:])


if __name__ == "__main__":
    raise SystemExit(main())
