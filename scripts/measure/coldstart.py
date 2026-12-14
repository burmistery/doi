#!/usr/bin/env python3
"""Замер холодного старта Stead на живом iPhone: kill -> launch -> первый кадр.

Все замеры внутри одного процесса: один RSD-хендшейк на весь прогон, поэтому
время запуска приложения не искажается стартом python (в отличие от вызовов
./scripts/devcheck.py, каждый из которых сам стоит ~1.8 с).

Печать: по строке TSV на попытку + отладочные строки кадров.
"""
from __future__ import annotations

import asyncio
import io
import sys
import time
from pathlib import Path

from PIL import Image

from pymobiledevice3.remote.core_device.app_service import AppServiceService
from pymobiledevice3.remote.core_device.screen_capture_service import ScreenCaptureService
from pymobiledevice3.remote.userspace_tunnel import establish_userspace_rsd

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from device_gate import require_device_ok  # noqa: E402  — режим устройства: off/allow/auto

BUNDLE = "XTL-GNWR3RGYB2.dev.stead.app"
UDID = "00008140-001A5C280C08801C"
SIZE = (36, 78)


def fingerprint(png: bytes) -> list[int]:
    im = Image.open(io.BytesIO(png)).convert("L").resize(SIZE)
    return list(im.tobytes())


def dist(a: list[int], b: list[int]) -> float:
    return sum(abs(x - y) for x, y in zip(a, b)) / len(a)


async def stead_pids(app: AppServiceService) -> list[int]:
    """pid процессов, у которых исполняемый файл лежит в Stead.app (list-processes зовёт их executableURL)."""
    pids = []
    for p in await app.list_processes():
        url = (p.get("executableURL") or {}).get("relative", "")
        if url.endswith("/Stead.app/Stead"):
            pids.append(int(p["processIdentifier"]))
    return pids


async def capture(svc: ScreenCaptureService, display: str | None) -> bytes:
    resp = await svc.capture_screenshot(display_unique_id=display)
    return resp["image"]


async def main() -> int:
    require_device_ok("scripts/measure/coldstart.py", sys.argv[1:])
    mode = sys.argv[1] if len(sys.argv) > 1 else "run"
    runs = int(sys.argv[2]) if len(sys.argv) > 2 else 5
    out = Path(sys.argv[3]) if len(sys.argv) > 3 else Path("/tmp/coldstart.tsv")

    rsd = await establish_userspace_rsd(serial=UDID)
    if rsd is None:
        print("нет RSD-соединения с устройством", file=sys.stderr)
        return 2

    async with AppServiceService(rsd) as app, ScreenCaptureService(rsd) as scr:
        display = await scr.active_display_unique_id()

        if mode == "calibrate":
            for pid in await stead_pids(app):
                print("pid", pid)
                await app.send_signal_to_process(pid, 9)
            await asyncio.sleep(2.0)
            home = await capture(scr, display)
            Path("/tmp/fp_home.png").write_bytes(home)
            hf = fingerprint(home)
            t0 = time.monotonic()
            await app.launch_application(BUNDLE, [], True)
            await asyncio.sleep(12)
            ui = await capture(scr, display)
            Path("/tmp/fp_ui.png").write_bytes(ui)
            uf = fingerprint(ui)
            print(f"dist(home,ui)={dist(hf,uf):.2f}")
            return 0

        rows = []
        for i in range(1, runs + 1):
            # 1. force-quit и домашний экран как эталон
            killed = False
            for pid in await stead_pids(app):
                await app.send_signal_to_process(pid, 9)
                killed = True
            await asyncio.sleep(2.0)
            home = await capture(scr, display)
            hf = fingerprint(home)
            Path(f"/tmp/cold_{i}_home.png").write_bytes(home)
            # прогрев: первый снимок после паузы стоит вдвое дороже (300 против 1300 мс)
            await capture(scr, display)
            await capture(scr, display)

            # 2. непрерывная съёмка экрана запускается ДО запуска: кадры идут подряд,
            #    без ожидания между ними, поэтому переход «домашний экран → приложение»
            #    попадает между двумя соседними кадрами (разрешение ~0.3 с).
            frames: list[tuple[float, float, float]] = []
            stop = asyncio.Event()

            async def sampler() -> None:
                while not stop.is_set():
                    a = time.monotonic()
                    try:
                        png = await capture(scr, display)
                    except Exception as e:  # noqa: BLE001
                        frames.append((a - t0, time.monotonic() - t0, -1000.0))
                        continue
                    b = time.monotonic()
                    d = dist(hf, fingerprint(png))
                    frames.append((a - t0, b - t0, d))
                    if d > 12.0 and first_png[0] is None:
                        first_png[0] = png

            # t0 — момент отправки запроса на запуск
            t0 = time.monotonic()
            wall0 = time.time()
            first_png: list[bytes | None] = [None]
            task = asyncio.create_task(sampler())
            await app.launch_application(BUNDLE, [], True)
            deadline = time.monotonic() + 12.0
            while time.monotonic() < deadline:
                await asyncio.sleep(0.05)
                if first_png[0] is not None and (time.monotonic() - t0) > 2.5:
                    break
            stop.set()
            await task

            first_frame = None
            last_home = 0.0
            first_wall = None
            for a, b, d in frames:
                if d > 12.0 and first_frame is None:
                    first_frame = (a, b)
                    first_wall = time.strftime(
                        "%H:%M:%S", time.localtime(wall0 + (a + b) / 2)
                    )
                    break
                last_home = b

            # 3. ещё 3 с и итоговый кадр (UI реально на экране)
            await asyncio.sleep(3.0)
            ui = await capture(scr, display)
            Path(f"/tmp/cold_{i}_ui.png").write_bytes(ui)
            d_ui = dist(hf, fingerprint(ui))

            if first_frame:
                lo, hi = first_frame
                rows.append(
                    [
                        str(i),
                        f"{last_home*1000:.0f}",
                        f"{lo*1000:.0f}",
                        f"{hi*1000:.0f}",
                        f"{(lo+hi)/2*1000:.0f}",
                        first_wall or "",
                        f"{d_ui:.1f}",
                        str(len(frames)),
                        "kill" if killed else "was-dead",
                    ]
                )
                print(f"попытка {i}: кадр с приложением в {lo*1000:.0f}–{hi*1000:.0f} мс "
                      f"(последний домашний кадр {last_home*1000:.0f} мс), "
                      f"кадров до него {len(frames)}, эталон-дист {d_ui:.1f}", flush=True)
            else:
                rows.append([str(i), "", "", "", "", "", f"{d_ui:.1f}", str(len(frames)), "no-frame"])
                print(f"попытка {i}: первого кадра не дождались за 25 с, dist={d_ui:.1f}", flush=True)
            print("  кадры (старт, конец, dist):", frames[:8], flush=True)

        out.write_text("run\tlast_home_ms\tlo_ms\thi_ms\tmid_ms\twall\tui_dist\tframes\tkill\n" + "\n".join("\t".join(r) for r in rows) + "\n")
        print("TSV:", out)
    return 0


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
