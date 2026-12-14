#!/usr/bin/env python3
"""Режим устройства Stead: единственный вход «можно ли трогать iPhone».

Телефон не наш: днём он у владельца, и любое касание — снимок, тап, дерево
доступности — видно на его экране. Поэтому доступ решает файл режима, а не
аккуратность воркера:

    ~/.hermes/stead-device-mode      (одна строка)
        off     запрещено; так же считается, если файла нет (значение по умолчанию);
        allow   владелец разрешил;
        auto    разрешено только ночью, с 23:00 до 08:00 локального времени.

У разрешения два входа, и файл — главный: его читает гейт и сам решает по режиму.
Второй вход — ручная переменная человека, `STEAD_DEVICE_OK=1 <команда>`: она
разрешает один конкретный вызов, не меняя режим (пригодится, когда файл трогать
нельзя). Обратной силы у файла нет: `allow` работает и без переменной — её
отсутствие режим не ломает. `STEAD_ALLOW_RAW_HID` не значит ничего.

Запрет — это отказ, а не предупреждение: код 2, сообщение в stderr и строка в
журнале отказов ~/.hermes/logs/device-refusals.log. В журнале — какой механизм
проверялся (`gate=mode-file`), какой режим был в файле, что было записано в файле
и была ли переменная, плюс скрипт, аргументы, карточка и ppid. Без этого
«почему allow не сработал» снова выясняется по переписке.

Точки входа (все делегируют сюда, своих копий проверки нет):
    python:      from device_gate import require_device_ok
    шелл:        python3 "$ROOT/scripts/device_gate.py" require <скрипт> "$@"
    обёртка:     scripts/pymobiledevice3-shim.sh ставит гейт перед бинарём
                 pymobiledevice3 (scripts/install-device-gate.sh)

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

MODE_FILE_REL = ".hermes/stead-device-mode"
MODE_FILE_HINT = f"~/{MODE_FILE_REL}"
HINT = f"Включить: echo allow > {MODE_FILE_HINT}"
OFF_MESSAGE = f"Устройство отключено (режим off). {HINT}"
# Вторая строка — та же, что в прежнем гейте: её ищут глазами в выводе.
OWNER_LINE = "к телефону сейчас нельзя: днём устройство у владельца, боты к нему не подходят."


def mode_file() -> Path:
    return Path(os.environ.get("STEAD_DEVICE_MODE_FILE") or Path.home() / MODE_FILE_REL)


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


def env_override() -> bool:
    """Ручное разрешение человека на один вызов: STEAD_DEVICE_OK=1 <команда>."""
    return os.environ.get("STEAD_DEVICE_OK", "").strip() == "1"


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


def decision(now: _dt.datetime | None = None) -> tuple[bool, str]:
    """(можно ли, чем разрешено): файл режима главный, переменная — ручной вход."""
    mode, _raw = read_mode()
    if mode == MODE_ALLOW:
        return True, "file:allow"
    if mode == MODE_AUTO and is_night(now):
        return True, "file:auto"
    if env_override():
        return True, "env:STEAD_DEVICE_OK"
    return False, "mode-file"


def is_allowed(now: _dt.datetime | None = None) -> bool:
    return decision(now)[0]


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


def log_refusal(who: str, args: list[str], mode: str, raw: str) -> None:
    """Строка отказа: что проверяли и что было в файле в этот момент."""
    path = log_file()
    stamp = current_time().astimezone().isoformat(timespec="seconds")
    flat_args = " ".join(args).replace("\n", " ")
    env_state = "set(=1)" if env_override() else ("set" if "STEAD_DEVICE_OK" in os.environ else "unset")
    line = (
        f"{stamp} gate=mode-file mode={mode} raw={raw!r} env={env_state} "
        f"file={mode_file()} script={who or '-'} args={flat_args or '-'} {_caller_notice()}\n"
    )
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("a", encoding="utf-8") as handle:
            handle.write(line)
    except OSError as exc:  # журнал не должен подменять собой отказ
        print(f"не смог записать в {path}: {exc}", file=sys.stderr)


def require_device_ok(who: str = "", args: list[str] | None = None) -> None:
    """Отказ с кодом 2, если режим не разрешает устройство. Иначе — молча дальше.

    Разрешение — не только «молча дальше»: в окружение ставится STEAD_DEVICE_OK=1,
    чтобы вторичные проверки в скриптах и дочерние процессы видели то же решение.
    """
    allowed, _how = decision()
    if allowed:
        os.environ["STEAD_DEVICE_OK"] = "1"
        return
    mode, raw = read_mode()
    log_refusal(who or Path(sys.argv[0]).name, list(args or []), mode, raw)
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
    if command == "shim":
        # Обёртка бинаря pymobiledevice3: гейт, потом exec настоящего бинаря.
        if not rest:
            print("shim: нужен путь к бинарю", file=sys.stderr)
            return 2
        target, target_args = rest[0], rest[1:]
        require_device_ok(Path(target).name, target_args)
        try:
            os.execv(target, [target, *target_args])
        except OSError as exc:
            print(f"не смог запустить {target}: {exc}", file=sys.stderr)
            return 1
    if command == "status":
        mode, raw = read_mode()
        allowed, how = decision()
        note = f" (в файле {raw!r})" if raw and raw not in MODES else ""
        verdict = f"разрешено ({how})" if allowed else "запрещено"
        print(f"режим {mode}{note}: {verdict}; файл {mode_file()}")
        return 0
    print(f"неизвестная команда {command}: есть require, shim, status", file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
