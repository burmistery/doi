#!/usr/bin/env python3
"""Режим устройства Stead: единственный вход «можно ли трогать iPhone».

Телефон не наш: днём он у владельца, и любое касание — снимок, тап, дерево
доступности — видно на его экране. Поэтому доступ решает файл режима, а не
аккуратность воркера:

    ~/.hermes/stead-device-mode      (одна строка)
        off     запрещено; так же считается, если файла нет (значение по умолчанию);
        allow   владелец разрешил;
        auto    разрешено только ночью, с 23:00 до 08:00 локального времени.

Запрет — это отказ, а не предупреждение: код 2, сообщение в stderr и строка в
журнале отказов ~/.hermes/logs/device-refusals.log (время, скрипт, аргументы,
карточка, ppid). Один режим, один файл.

Обхода нет. Переменные окружения вроде STEAD_ALLOW_RAW_HID и STEAD_DEVICE_OK
запрет не отменяют: режим меняет только владелец — файлом.

Из python-скрипта:

    from device_gate import require_device_ok
    require_device_ok("scripts/devcheck.py", sys.argv[1:])

Из шелл-скрипта:

    python3 "$ROOT/scripts/device_gate.py" require scripts/keep-awake.sh "$@" || exit $?

Посмотреть режим, ничего не трогая: python3 scripts/device_gate.py status

Тестовые подпорки (только для scripts/test-device-mode.sh):
    STEAD_DEVICE_MODE_FILE  другой файл режима;
    STEAD_DEVICE_LOG        другой журнал отказов;
    STEAD_DEVICE_NOW        время в формате HH:MM — чтобы проверить auto днём и ночью.
"""

from __future__ import annotations

import datetime as _dt
import os
import sys
from pathlib import Path

MODE_OFF = "off"
MODE_ALLOW = "allow"
MODE_AUTO = "auto"
MODES = (MODE_OFF, MODE_ALLOW, MODE_AUTO)

NIGHT_START = 23  # auto: с 23:00
NIGHT_END = 8     # auto: до 08:00

HINT = "Включить: echo allow > ~/.hermes/stead-device-mode"
OFF_MESSAGE = f"Устройство отключено (режим off). {HINT}"
# Вторая строка — та же, что в прежнем гейте: её ищут глазами в выводе.
OWNER_LINE = "к телефону сейчас нельзя: днём устройство у владельца, боты к нему не подходят."


def mode_file() -> Path:
    return Path(os.environ.get("STEAD_DEVICE_MODE_FILE") or Path.home() / ".hermes/stead-device-mode")


def log_file() -> Path:
    return Path(os.environ.get("STEAD_DEVICE_LOG") or Path.home() / ".hermes/logs/device-refusals.log")


def read_mode() -> tuple[str, str]:
    """(режим, что было записано в файле). Нет файла — off; непонятное — тоже off."""
    path = mode_file()
    try:
        raw = path.read_text(encoding="utf-8").strip().lower()
    except OSError:
        return MODE_OFF, ""
    if raw in MODES:
        return raw, raw
    return MODE_OFF, raw


def current_time() -> _dt.datetime:
    """Локальное время; STEAD_DEVICE_NOW (HH:MM) подменяет его в тестах."""
    fixed = os.environ.get("STEAD_DEVICE_NOW", "").strip()
    if fixed:
        hour, _, minute = fixed.partition(":")
        now = _dt.datetime.now()
        try:
            return now.replace(hour=int(hour), minute=int(minute or 0), second=0, microsecond=0)
        except ValueError:
            return now
    return _dt.datetime.now()


def is_night(now: _dt.datetime | None = None) -> bool:
    moment = now or current_time()
    return moment.hour >= NIGHT_START or moment.hour < NIGHT_END


def is_allowed(now: _dt.datetime | None = None) -> bool:
    mode, _raw = read_mode()
    if mode == MODE_ALLOW:
        return True
    if mode == MODE_AUTO:
        return is_night(now)
    return False


def refusal_message(mode: str, raw: str) -> str:
    if mode == MODE_AUTO:
        head = (f"Устройство отключено (режим auto: разрешено с {NIGHT_START:02d}:00 "
                f"до {NIGHT_END:02d}:00). {HINT}")
    elif raw and raw not in MODES:
        head = f"Устройство отключено (в файле режима {raw!r}, понимаю только off/allow/auto). {HINT}"
    else:
        head = OFF_MESSAGE
    return f"{head}\n{OWNER_LINE}"


def _caller_notice() -> str:
    """Кто вызвал: карточка воркера и pid родителя — по ним отказ находят на доске."""
    task = os.environ.get("HERMES_KANBAN_TASK", "").strip() or "-"
    return f"task={task} ppid={os.getppid()}"


def log_refusal(who: str, args: list[str], mode: str) -> None:
    path = log_file()
    stamp = current_time().astimezone().isoformat(timespec="seconds")
    flat_args = " ".join(args).replace("\n", " ")
    line = f"{stamp} script={who or '-'} args={flat_args or '-'} {_caller_notice()} mode={mode}\n"
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("a", encoding="utf-8") as handle:
            handle.write(line)
    except OSError as exc:  # журнал не должен подменять собой отказ
        print(f"не смог записать в {path}: {exc}", file=sys.stderr)


def require_device_ok(who: str = "", args: list[str] | None = None) -> None:
    """Отказ с кодом 2, если режим не разрешает устройство. Иначе — молча дальше.

    Разрешение — не только «молча дальше»: при allow в окружение ставится
    STEAD_DEVICE_OK=1, чтобы вторичные проверки в скриптах и дочерние процессы
    видели то же решение. Обратной силы у переменной нет: при off она запрет не
    отменяет — режим читается только из файла.
    """
    mode, raw = read_mode()
    if mode == MODE_ALLOW or (mode == MODE_AUTO and is_night()):
        os.environ["STEAD_DEVICE_OK"] = "1"
        return
    log_refusal(who or Path(sys.argv[0]).name, list(args or []), mode)
    print(refusal_message(mode, raw), file=sys.stderr)
    raise SystemExit(2)


def _usage() -> None:
    print(__doc__)


def main(argv: list[str]) -> int:
    if not argv or argv[0] in ("-h", "--help", "help"):
        _usage()
        return 0
    command, rest = argv[0], argv[1:]
    if command == "require":
        who = rest[0] if rest else ""
        require_device_ok(who, rest[1:])
        return 0
    if command == "status":
        mode, raw = read_mode()
        verdict = "разрешено" if is_allowed() else "запрещено"
        note = f" (в файле {raw!r})" if raw and raw not in MODES else ""
        print(f"{mode}{note}: {verdict}; файл {mode_file()}")
        return 0
    print(f"неизвестная команда {command}: есть require, status", file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
