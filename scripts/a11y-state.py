#!/usr/bin/env python3
"""Состояние экрана iPhone одним JSON: заблокирован ли, что в дереве доступности.

Запускается интерпретатором pymobiledevice3 (в системном python его нет):

    ~/.local/pymd3/bin/python scripts/a11y-state.py

Печатает:

    {"locked": bool|null, "captions": [...], "state": "...", "entered": 0|null,
     "attempts_left": int|null, "attempts_failed": int|null, "error": null}

`state` — одно из:

    unlocked   экран разблокирован (SpringBoard или приложение на переднем плане)
    keypad     поле кода и цифровая клавиатура на экране — можно вводить
    passcode   есть только кнопка/подсказка «Use Passcode»/«Введите код», клавиатуры нет
    biometric  на экране приглашение Face ID/Touch ID без поля кода
    swipe      локскрин без подсказок — нужно смахнуть вверх
    off        дерева нет (экран погашен или телефон не отвечает)
    error      дерево не снялось

Почему отдельный скрипт: рамок элементов (`AXFrame`) этот сервис на iOS 27 не
отдаёт — возвращает null, — поэтому координаты для касаний из дерева взять
нельзя. Зато подписи отдаются полностью, и по ним состояние определяется
однозначно: «Passcode field, 2 of 4 values entered» — это ровно «клавиатура на
экране, введено 2 цифры».
"""

from __future__ import annotations

import asyncio
import json
import re
import sys
from pathlib import Path

from pymobiledevice3.cli.developer.accessibility import _is_device_locked
from pymobiledevice3.lockdown import create_using_usbmux
from pymobiledevice3.services.accessibilityaudit import AccessibilityAudit

sys.path.insert(0, str(Path(__file__).resolve().parent))
from device_gate import require_device_ok  # noqa: E402  — режим устройства: off/allow/auto

KEYPAD = re.compile(r"Keyboard Key|Passcode field|Клавиша|Поле кода", re.I)
ENTERED = re.compile(r"(\d+)\s+of\s+(\d+)\s+values entered|введено\s+(\d+)\s+из\s+(\d+)", re.I)
PASSCODE_PROMPT = re.compile(
    r"Use Passcode|Использовать код|Enter Passcode|Введите код|Введите код-пароль", re.I
)
BIOMETRIC = re.compile(r"Face ID|Touch ID|Swipe up for Face|Смахните вверх", re.I)
# Бюджет попыток локскрина. Надписей две, и они про разное: «осталось N попыток» —
# сколько ещё можно, «N Failed Passcode Attempts» / «после N неудачных попыток» —
# сколько уже сожгли. Держим их разными полями: свести оба числа в одно значит
# перевернуть защиту от стирания (5 неудач читались бы как «ещё 5 можно»).
# Голое «Повторите попытку через 5 минут» числа не несёт — его ловит WRONG.
ATTEMPTS_LEFT = re.compile(
    r"Осталось\s+(\d+)\s+попыт|(\d+)\s+попыт\w*\s+(?:остал|left)", re.I
)
ATTEMPTS_FAILED = re.compile(
    r"(\d+)\s+Failed Passcode Attempts?|(?:после|через)\s+(\d+)\s+неудач", re.I
)
WRONG = re.compile(
    r"Неверный код|Wrong Passcode|Try Again|Попробуйте ещё раз|Повторите попытку|"
    r"Повторная попытка|Passcode Incorrect|Код неверен",
    re.I,
)
EMERGENCY = re.compile(r"Emergency|Экстренный вызов|SOS", re.I)
LOCKSCREEN = re.compile(
    r"Show Notifications|Смахните вверх|Swipe up|Face ID|Passcode|код|Notifications", re.I
)


async def dump() -> dict:
    lockdown = await create_using_usbmux()
    locked = None
    try:
        locked = await _is_device_locked(lockdown)
    except Exception:  # noqa: BLE001 — состояние локскрина не должно валить команду
        locked = None
    captions: list[str] = []
    error = None
    try:
        async with AccessibilityAudit(lockdown) as service:
            async for element in service.iter_elements():
                if element.caption:
                    captions.append(element.caption)
                if len(captions) >= 300:
                    break
    except Exception as exc:  # noqa: BLE001
        error = f"{type(exc).__name__}: {exc}"
    return {"locked": locked, "captions": captions, "error": error}


def _first_int(captions: list[str], pattern: re.Pattern) -> int | None:
    """Первое число из первой подписи, где шаблон сработал; None — числа нет.

    Не `next(g for g in m.groups() if g)`: у шаблона есть ветки без группы, и такой
    разбор падал StopIteration прямо в classify — JSON не печатался вовсе, и unlock
    видел «a11y_error» вместо состояния экрана.
    """
    for caption in captions:
        found = pattern.search(caption)
        if not found:
            continue
        digits = next((g for g in found.groups() if g), None)
        if digits is not None:
            return int(digits)
    return None


def classify(blob: dict) -> dict:
    captions: list[str] = blob["captions"]
    joined = "\n".join(captions)
    entered = None
    for caption in captions:
        found = ENTERED.search(caption)
        if found:
            groups = [g for g in found.groups() if g is not None]
            if len(groups) >= 2:
                entered = int(groups[0])
                break

    if blob["locked"] is False:
        state = "unlocked"
    elif not captions:
        state = "off"
    elif KEYPAD.search(joined) or entered is not None:
        state = "keypad"
    elif PASSCODE_PROMPT.search(joined):
        state = "passcode"
    elif BIOMETRIC.search(joined):
        state = "biometric"
    elif LOCKSCREEN.search(joined):
        state = "swipe"
    else:
        # Экран отдаёт дерево приложения, но SpringBoard считает телефон
        # заблокированным — доверяем captions приложения: экран открыт.
        state = "unlocked" if blob["locked"] is None else "swipe"

    return {
        **blob,
        "state": state,
        "entered": entered,
        "wrong_code": bool(WRONG.search(joined) and state != "unlocked"),
        "emergency": bool(EMERGENCY.search(joined)),
        "attempts_left": _first_int(captions, ATTEMPTS_LEFT),
        "attempts_failed": _first_int(captions, ATTEMPTS_FAILED),
        "total_digits": (lambda m: int(m.group(2)) if m else None)(
            next((ENTERED.search(c) for c in captions if ENTERED.search(c)), None)
        ),
    }


def main() -> int:
    # Режим устройства: при off отказ до подключения к usbmuxd.
    require_device_ok("scripts/a11y-state.py", sys.argv[1:])
    try:
        blob = asyncio.run(dump())
    except Exception as exc:  # noqa: BLE001
        print(json.dumps({"state": "error", "error": f"{type(exc).__name__}: {exc}", "locked": None,
                          "captions": [], "entered": None, "wrong_code": False,
                          "emergency": False, "attempts_left": None, "attempts_failed": None},
                         ensure_ascii=False))
        return 1
    print(json.dumps(classify(blob), ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
