#!/usr/bin/env python3
"""Проверка обёртки разблокировки без телефона.

Обёртка не умеет «почти» работать: одно чтение состояния — ~3 с, а неверный код
сжигает попытку на настоящем телефоне. Поэтому проверяем её на копии в
одноразовом дереве: `scripts/unlock-phone.sh` копируется в `tmp/scripts/`, рядом
кладётся заглушка `devcheck.py`. ROOT считается от места скрипта, так что
`dist/` (журнал попыток и замок) попадает в `tmp` — рабочее состояние
репозитория тест не трогает, телефон не нужен.

    ./scripts/test-unlock-phone.py
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent

# Заглушка devcheck.py. Пишет каждый вызов в журнал (STUB_LOG) и играет роль:
# --state печатает STUB_STATE, настоящая разблокировка возвращает STUB_RESULT
# (и спит STUB_SLEEP секунд, чтобы проверить flock).
STUB = '''#!/usr/bin/env python3
import json
import os
import sys
import time

log = os.environ["STUB_LOG"]
args = sys.argv[1:]
with open(log, "a", encoding="utf-8") as handle:
    handle.write(json.dumps({"args": args,
                             "raw_hid": os.environ.get("STEAD_ALLOW_RAW_HID")}) + "\\n")

state = os.environ.get("STUB_STATE", "keypad")
if args[:2] == ["unlock", "--state"]:
    if state == "error":
        print("unlock: состояние экрана не прочитано — заглушка: телефон отключён",
              file=sys.stderr)
        sys.exit(1)
    print(state)
    print("unlock: состояние " + state, file=sys.stderr)
    sys.exit(0)

if args and args[0] == "unlock":
    delay = float(os.environ.get("STUB_SLEEP", "0"))
    if delay:
        time.sleep(delay)
    if os.environ.get("STUB_RESULT", "1") == "0":
        print("разблокировано")
        sys.exit(0)
    print("unlock: fail, reason=wrong_code", file=sys.stderr)
    sys.exit(1)

print("заглушка: неожиданный вызов " + repr(args), file=sys.stderr)
sys.exit(3)
'''

failures: list[str] = []


def check(condition: bool, what: str) -> None:
    if condition:
        print(f"  ✓ {what}")
    else:
        print(f"  ✗ {what}")
        failures.append(what)


class Bed:
    """Одноразовое дерево: копия обёртки + заглушка devcheck.py."""

    def __init__(self) -> None:
        self.root = Path(tempfile.mkdtemp(prefix="unlock-test-"))
        (self.root / "scripts").mkdir()
        shutil.copy2(SCRIPTS / "unlock-phone.sh", self.root / "scripts" / "unlock-phone.sh")
        stub = self.root / "scripts" / "devcheck.py"
        stub.write_text(STUB, encoding="utf-8")
        stub.chmod(0o755)
        self.log = self.root / "calls.jsonl"
        self.log.touch()

    def env(self, *, state: str = "keypad", result: str = "1", sleep: str = "0") -> dict:
        env = {**os.environ, "STUB_LOG": str(self.log), "STUB_STATE": state,
               "STUB_RESULT": result, "STUB_SLEEP": sleep}
        env.pop("STEAD_PASSCODE", None)
        env.pop("STEAD_ALLOW_RAW_HID", None)
        return env

    def run(self, *args: str, state: str = "keypad", result: str = "1",
            sleep: str = "0", timeout: float = 30) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", str(self.root / "scripts/unlock-phone.sh"), *args],
            capture_output=True, text=True, timeout=timeout,
            env=self.env(state=state, result=result, sleep=sleep),
        )

    def start(self, *args: str, state: str = "keypad", result: str = "1",
              sleep: str = "0") -> subprocess.Popen:
        return subprocess.Popen(
            ["bash", str(self.root / "scripts/unlock-phone.sh"), *args],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            env=self.env(state=state, result=result, sleep=sleep),
        )

    def calls(self) -> list[dict]:
        return [json.loads(line) for line in self.log.read_text(encoding="utf-8").splitlines()
                if line.strip()]

    def attempts(self) -> list[str]:
        journal = self.root / "dist" / ".unlock.attempts"
        if not journal.exists():
            return []
        return [line for line in journal.read_text(encoding="utf-8").splitlines() if line.strip()]

    def attempts_used(self) -> list[dict]:
        """Вызовы, которые реально вводили код (не --state)."""
        return [call for call in self.calls()
                if call["args"][:1] == ["unlock"] and "--state" not in call["args"]]


def clean(result: subprocess.CompletedProcess) -> str:
    return (result.stdout or "") + (result.stderr or "")


def main() -> int:
    print("--dry-run и --state (ни одного нажатия):")
    bed = Bed()
    result = bed.run("--dry-run")
    check(result.returncode == 0, f"keypad: код выхода 0 (получено {result.returncode})")
    check(result.stdout.strip() == "keypad", f"stdout — только состояние (получено {result.stdout!r})")
    check("клавиатура" in result.stderr, "человеку в stderr — что на экране")
    check(not bed.attempts_used(), "ни одной попытки не было: только чтение состояния")
    check(all(call["args"] == ["unlock", "--state"] for call in bed.calls()),
          "обёртка спрашивает состояние через --state, а не парсит прозу")

    bed = Bed()
    result = bed.run("--state")
    check(result.returncode == 0 and result.stdout.strip() == "keypad",
          "--state тоже печатает одно состояние")
    check("клавиатура" not in result.stderr, "--state без прозы в stderr")

    bed = Bed()
    result = bed.run("--dry-run", state="unlocked")
    check(result.returncode == 0 and result.stdout.strip() == "unlocked",
          "уже разблокирован — состояние unlocked, код 0")
    check("код не вводился" in result.stderr, "и это сказано словами")
    check(not bed.attempts_used(), "код не вводился")

    print("Телефон недоступен — не `off` и не «ошибка»:")
    bed = Bed()
    result = bed.run("--dry-run", state="error")
    check(result.returncode != 0, f"код выхода ≠0 (получено {result.returncode})")
    check(result.stdout.strip() == "", "машинного состояния нет: пустой stdout, а не выдуманный off")
    check("телефон недоступен" in result.stderr, "причина словами: «телефон недоступен»")
    check("телефон отключён" in result.stderr, "и подробность от devcheck")
    check("Traceback" not in clean(result), "без traceback")
    check(not bed.attempts_used(), "нажатий не было")

    bed = Bed()
    result = bed.run("--dry-run", state="неведомое")
    check(result.returncode != 0, "непонятное состояние — отказ, а не «наверное, off»")
    check("непонятным состоянием" in result.stderr, "и объяснение, что ответ был непонятен")
    check(not bed.attempts_used(), "нажатий не было")

    print("Бюджет попыток (2 за 30 минут без --force):")
    bed = Bed()
    first = bed.run("1111")
    check(first.returncode == 1, f"неудача — код 1 (получено {first.returncode})")
    check(len(bed.attempts()) == 1, "попытка записана в журнал")
    check(bed.attempts_used()[0]["raw_hid"] == "1",
          "настоящая попытка идёт с STEAD_ALLOW_RAW_HID=1 (осознанный обход)")

    second = bed.run("1111")
    check(second.returncode == 1 and len(bed.attempts()) == 2,
          "вторая попытка в бюджете выполняется")

    third = bed.run("1111")
    check(third.returncode == 2, f"третья — отказ обёртки, код 2 (получено {third.returncode})")
    check(len(bed.attempts_used()) == 2, "и код не вводился: попытки не сгорели")
    check("Повторить можно через" in third.stderr and "мин" in third.stderr,
          "сказано, когда можно повторить")
    check("Стирать данные" in third.stderr, "и почему бюджет вообще есть")
    check(not any("1111" in line for line in bed.attempts()), "код в журнал не попал")

    forced = bed.run("--force", "1111")
    check(forced.returncode == 1 and len(bed.attempts_used()) == 3,
          "--force выполняет попытку мимо бюджета")

    fresh = Bed()
    for _ in range(2):
        fresh.run("1111")
    old = int(time.time()) - 31 * 60
    (fresh.root / "dist" / ".unlock.attempts").write_text(f"{old}\n{old}\n", encoding="utf-8")
    result = fresh.run("1111")
    check(result.returncode == 1 and len(fresh.attempts_used()) == 3,
          "попытки старше 30 минут бюджет не держат")

    print("Успех бюджет не тратит:")
    bed = Bed()
    bed.run("1111")
    check(len(bed.attempts()) == 1, "неудача — попытка записана")
    result = bed.run("1111", result="0")
    check(result.returncode == 0, f"успех — код 0 (получено {result.returncode})")
    check(result.stdout.strip() == "unlocked", "stdout — unlocked")
    check(len(bed.attempts()) == 1, "успешная попытка из бюджета убрана")

    print("dry-run бюджетом не ограничен:")
    bed = Bed()
    for _ in range(2):
        bed.run("1111")
    before = len(bed.calls())
    result = bed.run("--dry-run")
    check(result.returncode == 0, f"исчерпанный бюджет не мешает посмотреть экран (получено {result.returncode})")
    check(result.stdout.strip() == "keypad", "и состояние печатается")
    check(len(bed.calls()) == before + 1, "лишних нажатий нет: только чтение состояния")

    print("flock: второй не печатает параллельно:")
    bed = Bed()
    holder = bed.start("1111", sleep="6")
    try:
        deadline = time.time() + 10
        while time.time() < deadline and len(bed.attempts_used()) < 1:
            time.sleep(0.05)
        check(len(bed.attempts_used()) == 1, "первый процесс начал попытку")
        intruder = bed.run("1111", timeout=15)
        check(intruder.returncode == 2, f"второй — отказ, код 2 (получено {intruder.returncode})")
        check("уже разблокирует" in intruder.stderr, "и понятный текст про занятость")
        check(len(bed.attempts_used()) == 1, "второй код не печатал: попытка одна")
    finally:
        holder.communicate(timeout=20)
    check(holder.returncode == 1, f"первый дошёл до своего результата (получено {holder.returncode})")

    print("Без кода попытка не тратится:")
    bed = Bed()
    result = bed.run()
    check(result.returncode == 2, f"нет кода — отказ, код 2 (получено {result.returncode})")
    check("нужен код" in result.stderr, "и подсказка, как передать код")
    check(not bed.attempts_used(), "попытка не потрачена")

    print()
    if failures:
        print(f"ПРОВАЛ: {len(failures)} проверок — {', '.join(failures)}")
        return 1
    print("все проверки прошли")
    return 0


if __name__ == "__main__":
    sys.exit(main())
