#!/usr/bin/env python3
"""Сколько грузится гостевая ОС и что видно пользователю в это время.

Сценарий: force-quit приложения → запуск → опрос Docker API гостя, пока не ответит
`/version`. По пути снимаются кадры (5/15/30/45/60/90 с), чтобы поймать индикатор
прогресса, и, если ждать надоело, фиксируется отмена.

    python3 scripts/measure/guestboot.py [/tmp/gbout]

Печатает: время запуск → первый ответ демона, кадры в /tmp/guestboot_*.png и
текст дерева доступности на момент ожидания.
"""
from __future__ import annotations

import asyncio
import json
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

from pymobiledevice3.remote.core_device.app_service import AppServiceService
from pymobiledevice3.remote.userspace_tunnel import establish_userspace_rsd

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from device_gate import require_device_ok  # noqa: E402  — режим устройства: off/allow/auto

BUNDLE = "XTL-GNWR3RGYB2.dev.stead.app"
UDID = "00008140-001A5C280C08801C"
PMD = Path.home() / ".local/pymd3/bin/pymobiledevice3"
LOCAL_PORT = 23791
GUEST_PORT = 23750
SHOT_SECONDS = (5, 15, 30, 45, 60, 90, 120)


def api(path: str, timeout: float = 6.0) -> str:
    with urllib.request.urlopen(f"http://127.0.0.1:{LOCAL_PORT}{path}", timeout=timeout) as r:
        return r.read().decode("utf-8", "replace")


async def steady_pids(app: AppServiceService) -> list[int]:
    pids = []
    for p in await app.list_processes():
        if ((p.get("executableURL") or {}).get("relative", "")).endswith("/Stead.app/Stead"):
            pids.append(int(p["processIdentifier"]))
    return pids


async def main() -> int:
    require_device_ok("scripts/measure/guestboot.py", sys.argv[1:])
    prefix = Path(sys.argv[1]) if len(sys.argv) > 1 else Path("/tmp/guestboot")
    rsd = await establish_userspace_rsd(serial=UDID)

    # проброс порта к гостю поднимаем заранее: он же нужен как проба готовности
    fwd = subprocess.Popen(
        [str(PMD), "--no-color", "usbmux", "forward", str(LOCAL_PORT), str(GUEST_PORT)],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    await asyncio.sleep(2.0)

    async with AppServiceService(rsd) as app:
        for pid in await steady_pids(app):
            await app.send_signal_to_process(pid, 9)
        await asyncio.sleep(3.0)
        print("приложение погашено, залогировано", time.strftime("%H:%M:%S"))

        t0 = time.monotonic()
        wall0 = time.strftime("%H:%M:%S")
        await app.launch_application(BUNDLE, [], True)
        print(f"запуск отправлен в {wall0}")

        shots = list(SHOT_SECONDS)
        ready = None
        last_err = ""
        shot_proc: dict[int, subprocess.Popen] = {}
        # снимки заказываем асинхронно, чтобы опрос API не ждал
        import subprocess as sp

        while True:
            el = time.monotonic() - t0
            if shots and el >= shots[0]:
                s = shots.pop(0)
                shot_proc[s] = sp.Popen(
                    ["./scripts/devcheck.py", "shot", f"{prefix}_{s}s.png"],
                    stdout=sp.DEVNULL,
                    stderr=sp.DEVNULL,
                )
            try:
                txt = await asyncio.to_thread(api, "/version", 4.0)
                if "ApiVersion" in txt:
                    ready = time.monotonic() - t0
                    print(f"гостевой docker ответил через {ready:.1f} с: {txt.strip()}")
                    break
            except (urllib.error.URLError, OSError) as e:
                last_err = f"{type(e).__name__}: {e}"
            if el > 240:
                print(f"за 240 с демон не ответил, последняя ошибка: {last_err}")
                break
            await asyncio.sleep(0.5)

        for s, p in shot_proc.items():
            p.wait()
        fwd.terminate()
        print("снимки:", " ".join(f"{prefix}_{s}s.png" for s in SHOT_SECONDS))
    return 0


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
