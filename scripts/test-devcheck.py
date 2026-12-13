#!/usr/bin/env python3
"""Проверка разбора локскрина и сторожа попыток без телефона.

`devcheck.py unlock` на устройстве проверяется только целиком: одно чтение
состояния — 2,6–3,0 с, а неверный код сжигает попытку. Поэтому ядро — разбор
подписей доступности и решение «вводить или остановиться» — проверяется здесь
на выдуманных подписях: ни снимков, ни нажатий, pymobiledevice3 не нужен
(заглушки и падение, если кто-то попробует его позвать).

    ./scripts/test-devcheck.py
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import os
import sys
import types
from pathlib import Path
from typing import Any

SCRIPTS = Path(__file__).resolve().parent


def _stub(name: str, **attrs: object) -> types.ModuleType:
    module = types.ModuleType(name)
    for key, value in attrs.items():
        setattr(module, key, value)
    return module


async def _no_device(*_args: object, **_kwargs: object) -> None:
    raise AssertionError("телефон не трогаем: заглушка pymobiledevice3 вызвана")


# a11y-state.py импортирует три модуля pymobiledevice3 на входе: без заглушек
# его не загрузить на хосте, где pymobiledevice3 стоит только для устройства.
_accessibility = _stub("pymobiledevice3.cli.developer.accessibility",
                       _is_device_locked=_no_device)
_developer = _stub("pymobiledevice3.cli.developer", accessibility=_accessibility)
_cli = _stub("pymobiledevice3.cli", developer=_developer)
_lockdown = _stub("pymobiledevice3.lockdown", create_using_usbmux=_no_device)
_audit = _stub("pymobiledevice3.services.accessibilityaudit", AccessibilityAudit=_no_device)
_services = _stub("pymobiledevice3.services", accessibilityaudit=_audit)
_pymd3 = _stub("pymobiledevice3", cli=_cli, lockdown=_lockdown, services=_services)
for _name, _module in {
    "pymobiledevice3": _pymd3,
    "pymobiledevice3.cli": _cli,
    "pymobiledevice3.cli.developer": _developer,
    "pymobiledevice3.cli.developer.accessibility": _accessibility,
    "pymobiledevice3.lockdown": _lockdown,
    "pymobiledevice3.services": _services,
    "pymobiledevice3.services.accessibilityaudit": _audit,
}.items():
    sys.modules[_name] = _module


def _load(name: str, filename: str) -> Any:
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / filename)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


a11y_state = _load("a11y_state", "a11y-state.py")
devcheck = _load("devcheck", "devcheck.py")
# Настоящее чтение экрана: в тестах devcheck.screen_state подменяется заглушками,
# а для проверки обработки таймаута нужна исходная функция.
real_screen_state = devcheck.screen_state

failures: list[str] = []


def check(condition: bool, what: str) -> None:
    if condition:
        print(f"  ✓ {what}")
    else:
        print(f"  ✗ {what}")
        failures.append(what)


def classify(captions: list[str], locked: bool | None = True) -> dict:
    return a11y_state.classify({"locked": locked, "captions": captions, "error": None})


def screen(state: str, attempts_left: int | None = None,
           attempts_failed: int | None = None) -> dict:
    return {"state": state, "locked": True, "captions": ["Passcode field"],
            "entered": 0, "wrong_code": False, "emergency": False, "total_digits": 4,
            "attempts_left": attempts_left, "attempts_failed": attempts_failed}


def dry_run(args: list[str]) -> tuple[int, str]:
    """`cmd_unlock --dry-run` без единого нажатия: любой вызов pmd3 — провал."""
    def no_press(*_args: object, **_kwargs: object) -> None:
        raise AssertionError("dry-run не должен нажимать")

    saved = devcheck.pmd3
    devcheck.pmd3 = no_press
    out = io.StringIO()
    try:
        with contextlib.redirect_stdout(out):
            code = devcheck.cmd_unlock(args)
    finally:
        devcheck.pmd3 = saved
    return code, out.getvalue()


def call(func: Any, args: list[str]) -> tuple[int, str, str]:
    """Вызвать команду devcheck без телефона: die() — это SystemExit, не падение."""
    out, err = io.StringIO(), io.StringIO()
    try:
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = func(args)
    except SystemExit as exc:
        code = exc.code if isinstance(exc.code, int) else 1
    return code, out.getvalue(), err.getvalue()


def main() -> int:
    print("Разбор подписей (a11y-state.py):")
    keypad = classify(["Passcode field, 0 of 4 values entered", "1, Plays Sound, Keyboard Key"])
    check(keypad["state"] == "keypad", "поле кода и клавиатура — это keypad")
    check(keypad["total_digits"] == 4, "из «2 of 4 values entered» берётся 4")
    check(keypad["attempts_left"] is None and keypad["attempts_failed"] is None,
          "без надписи о попытках оба поля пустые")

    failed = classify(["3 Failed Passcode Attempts", "Enter Passcode"])
    check(failed["attempts_failed"] == 3, "«3 Failed Passcode Attempts» — это 3 неудачи")
    check(failed["attempts_left"] is None, "счётчик неудач не выдаётся за остаток")

    left = classify(["Осталось 2 попытки", "Passcode field, 1 of 4 values entered"])
    check(left["attempts_left"] == 2, "«осталось 2 попытки» — это остаток 2")
    check(left["attempts_failed"] is None, "остаток не выдаётся за счётчик неудач")

    lockout = classify(["Повторите попытку через 5 минут", "Enter Passcode"])
    check(lockout["state"] == "passcode", "блокировка по времени — не падение разбора")
    check(lockout["attempts_left"] is None and lockout["attempts_failed"] is None,
          "«через 5 минут» — не про попытки")
    check(lockout["wrong_code"] is True, "блокировку по времени unlock не повторяет")

    print("Остаток до стирания (devcheck.py):")
    check(devcheck._attempts_left({}) is None, "состояния нет — остаток неизвестен")
    check(devcheck._attempts_left(screen("keypad")) is None, "надписи нет — остаток неизвестен")
    check(devcheck._attempts_left(screen("keypad", attempts_left=4)) == 4,
          "«осталось 4» — остаток 4")
    check(devcheck._attempts_left(screen("keypad", attempts_failed=9)) == 1,
          "9 неудач при пороге 10 — осталась 1, а не 9")
    check(devcheck._attempts_left(screen("keypad", attempts_failed=12)) == 0,
          "больше порога — остаток 0, а не отрицательное число")
    check(devcheck._attempts_left(screen("keypad", attempts_left=6, attempts_failed=8)) == 2,
          "две надписи — берётся худшая")
    check(devcheck._attempts_left(screen("keypad", attempts_failed=9)) <= 2,
          "9 неудач — сторож отказывается вводить код")

    print("dry-run (devcheck.py, ни одного нажатия):")
    devcheck.screen_state = lambda: screen("keypad", attempts_failed=9)
    code, out = dry_run(["1234", "--dry-run"])
    check(code == 0, f"годное состояние — код выхода 0 (получено {code})")
    check("до стирания 1" in out, "печатает остаток до стирания")
    check("неудач=9" in out, "печатает счётчик неудач как есть")
    check("ввёл бы код из 4 цифр" in out, "печатает, что было бы сделано")

    devcheck.screen_state = lambda: {"state": "error", "locked": None, "captions": [],
                                     "entered": None, "wrong_code": False,
                                     "emergency": False, "total_digits": None,
                                     "attempts_left": None, "attempts_failed": None}
    code, out = dry_run(["--dry-run"])
    check(code == 1, f"дерево не снялось — код выхода 1 (получено {code})")
    check("нажатий не будет" in out, "и честно говорит, что нажатий не будет")

    print("Машинное состояние (devcheck.py unlock --state):")
    devcheck.screen_state = lambda: screen("keypad", attempts_failed=9)
    code, out, err = call(devcheck.cmd_unlock, ["--state"])
    check(code == 0, f"состояние прочитано — код 0 (получено {code})")
    check(out.strip() == "keypad", f"stdout — ровно состояние (получено {out!r})")
    check("до стирания 1" in err, "остаток до стирания — в stderr, а не в машинном stdout")
    check("unlock-phone" not in out, "в stdout нет ни слова прозы")

    devcheck.screen_state = lambda: {"state": "error", "locked": None, "captions": [],
                                     "entered": None, "wrong_code": False,
                                     "emergency": False, "total_digits": None,
                                     "attempts_left": None, "attempts_failed": None,
                                     "error": "заглушка: телефон отключён"}
    code, out, err = call(devcheck.cmd_unlock, ["--state"])
    check(code == 1, f"телефон недоступен — код 1 (получено {code})")
    check(out.strip() == "", "и никакого выдуманного состояния в stdout")
    check("не прочитано" in err and "отключён" in err, "причина — словами")
    check("Traceback" not in out + err, "без traceback")

    print("Прямой ввод с клавиатуры закрыт:")
    saved = os.environ.pop("STEAD_ALLOW_RAW_HID", None)
    pressed: list[tuple[str, ...]] = []
    saved_pmd3 = devcheck.pmd3
    devcheck.pmd3 = lambda *args, **_kwargs: pressed.append(args)
    try:
        code, out, err = call(devcheck.cmd_type, ["1234"])
        check(code == 1, f"type без обхода — отказ, код 1 (получено {code})")
        check("unlock-phone.sh" in err, "и подсказка: разблокировка через unlock-phone.sh")
        check(not pressed, "ни одной клавиши не нажато")
        check("Traceback" not in out + err, "без traceback")

        code, out, err = call(devcheck.cmd_key, ["backspace"])
        check(code == 1, f"key без обхода — отказ, код 1 (получено {code})")
        check("unlock-phone.sh" in err, "и та же подсказка")
        check(not pressed, "и ни одной клавиши не нажато")
        check("Traceback" not in out + err, "без traceback")

        os.environ["STEAD_ALLOW_RAW_HID"] = "1"
        code, out, err = call(devcheck.cmd_type, ["1234"])
        check(code == 0, f"type с STEAD_ALLOW_RAW_HID=1 — работает, код 0 (получено {code})")
        check(bool(pressed) and pressed[-1][:4] == ("developer", "core-device",
                                                    "universal-hid-service", "type"),
              "и печатает текст через universal-hid-service")

        pressed.clear()
        code, out, err = call(devcheck.cmd_key, ["backspace"])
        check(code == 0 and bool(pressed) and pressed[-1][:4] == ("developer", "core-device",
                                                                  "universal-hid-service", "key"),
              "key с обходом — работает")
    finally:
        devcheck.pmd3 = saved_pmd3
        os.environ.pop("STEAD_ALLOW_RAW_HID", None)
        if saved is not None:
            os.environ["STEAD_ALLOW_RAW_HID"] = saved

    print("Чтение экрана без traceback:")
    saved_run = devcheck.subprocess.run

    def timed_out(*_args: object, **_kwargs: object) -> None:
        raise devcheck.subprocess.TimeoutExpired(cmd="a11y-state.py", timeout=120)

    devcheck.subprocess.run = timed_out
    try:
        state = real_screen_state()
    finally:
        devcheck.subprocess.run = saved_run
    check(state["state"] == "error", "таймаут чтения — состояние error, а не падение")
    check("120" in (state.get("error") or ""), "и причина по-человечески: не ответило за 120 с")

    print()
    if failures:
        print(f"ПРОВАЛ: {len(failures)} проверок — {', '.join(failures)}")
        return 1
    print("все проверки прошли")
    return 0


if __name__ == "__main__":
    sys.exit(main())
