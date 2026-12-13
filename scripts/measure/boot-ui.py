#!/usr/bin/env python3
"""Замер интерфейса Stead во время подъёма среды: живы ли касания и когда экран
меняется после тапа.

Зачем отдельный скрипт, а не devcheck.py по одному вызову: каждый вызов
pymobiledevice3 — это свой RSD-хендшейк (~1.8 с), а разрешение замера должно быть
десятки миллисекунд, иначе «тап не дошёл» и «дошёл за 3 с» неразличимы. Здесь
один хендшейк на весь прогон, непрерывная съёмка кадров и тапы по расписанию.

    ./scripts/measure/boot-ui.py --out dist/qa/<время>-boot-ui

Что на выходе:
    frames.tsv       кадры: начало, конец, близость к домашнему экрану, к предыдущему
    taps.json        тапы по отметкам: когда сделан, через сколько экран сменился
    a11y-NN.txt      деревья доступности по отметкам (через devcheck.py a11y)
    report.md        таблица «t+ | вкладки | настройки | список | комментарий»

Телефон должен быть разблокирован заранее:
    ./scripts/devcheck.py unlock "<код>"
"""
from __future__ import annotations

import argparse
import asyncio
import io
import json
import os
import sys
import time
from pathlib import Path

from PIL import Image

from pymobiledevice3.remote.core_device.app_service import AppServiceService
from pymobiledevice3.remote.core_device.hid_service import IndigoHIDService
from pymobiledevice3.remote.core_device.screen_capture_service import ScreenCaptureService
from pymobiledevice3.remote.userspace_tunnel import establish_userspace_rsd

ROOT = Path(__file__).resolve().parent.parent.parent
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from device_gate import require_device_ok  # noqa: E402  — режим устройства: off/allow/auto

BUNDLE = os.environ.get("STEAD_BUNDLE", "XTL-GNWR3RGYB2.dev.stead.app")
UDID = os.environ.get("STEAD_UDID", "00008140-001A5C280C08801C")
DEVCHECK = ROOT / "scripts/devcheck.py"

SEG = (36, 78)          # сигнатура кадра: 36x78 серых точек
CONTENT = (5, 68)       # строки сигнатуры выше нижней панели вкладок
TAB_Y = 0.945
TABS = {"containers": 0.125, "images": 0.375, "volumes": 0.625, "settings": 0.875}


def fingerprint(png: bytes) -> bytes:
    im = Image.open(io.BytesIO(png)).convert("L").resize(SEG)
    return im.tobytes()


def dist(a: bytes, b: bytes) -> float:
    return sum(abs(x - y) for x, y in zip(a, b)) / len(a)


def content_dist(a: bytes, b: bytes) -> float:
    """Разница только в области контента: нижняя панель вкладок мигает и без тапа."""
    lo, hi = CONTENT[0] * SEG[0], CONTENT[1] * SEG[0]
    return dist(a[lo:hi], b[lo:hi])


async def stead_pids(app: AppServiceService) -> list[int]:
    pids = []
    for p in await app.list_processes():
        url = (p.get("executableURL") or {}).get("relative", "")
        if url.endswith("/Stead.app/Stead"):
            pids.append(int(p["processIdentifier"]))
    return pids


async def main() -> int:
    require_device_ok("scripts/measure/boot-ui.py", sys.argv[1:])
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("--marks", default="10,30,60,90")
    ap.add_argument("--total", type=float, default=130.0)
    ap.add_argument("--a11y", action="store_true", help="снимать деревья доступности по отметкам")
    args = ap.parse_args()

    marks = [float(m) for m in args.marks.split(",") if m.strip()]
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)

    rsd = await establish_userspace_rsd(serial=UDID)
    if rsd is None:
        print("нет RSD-соединения с устройством", file=sys.stderr)
        return 2

    taps: list[dict] = []
    a11y_log: list[dict] = []

    async with AppServiceService(rsd) as app, ScreenCaptureService(rsd) as scr, \
            IndigoHIDService(rsd) as hid:
        display = await scr.active_display_unique_id()

        async def capture() -> bytes:
            resp = await scr.capture_screenshot(display_unique_id=display)
            return resp["image"]

        # 1. Чистый старт: приложение убито, на экране домашний экран.
        for pid in await stead_pids(app):
            await app.send_signal_to_process(pid, 9)
        await asyncio.sleep(2.0)
        home = await capture()
        hf = fingerprint(home)
        (out / "00-home.png").write_bytes(home)
        await capture()
        await capture()  # прогрев: первый кадр после паузы вдвое дороже

        frames: list[dict] = []
        stop = asyncio.Event()
        t0 = time.monotonic()

        async def sampler() -> None:
            prev: bytes | None = None
            while not stop.is_set():
                a = time.monotonic()
                try:
                    png = await capture()
                except Exception as exc:  # noqa: BLE001 — кадр может не прийти
                    frames.append({"t": a - t0, "err": str(exc)[:60]})
                    await asyncio.sleep(0.1)
                    continue
                fp = fingerprint(png)
                frames.append({
                    "t": a - t0,
                    "d_end": time.monotonic() - t0,
                    "home": round(dist(hf, fp), 2),
                    "prev": round(content_dist(prev, fp), 2) if prev else 0.0,
                    "fp": fp,
                    "png": png if frames == [] or len(frames) % 40 == 0 else None,
                })
                prev = fp
                await asyncio.sleep(0.05)

        async def a11y(name: str) -> int:
            """Дерево доступности через devcheck (WDA): дочерний процесс, а не блок."""
            path = out / name
            started = time.monotonic()
            proc = await asyncio.create_subprocess_exec(
                sys.executable, str(DEVCHECK), "a11y",
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
            )
            stdout, _ = await proc.communicate()
            text = stdout.decode("utf-8", "replace")
            path.write_text(text, encoding="utf-8")
            lines = [l for l in text.splitlines() if l.strip()]
            a11y_log.append({"file": name, "lines": lines[:24], "count": len(lines),
                             "call_s": round(time.monotonic() - started, 2)})
            return len(lines)

        async def wait_change(ref_fp: bytes, ref_t: float, timeout: float) -> float | None:
            """Ждёт первый кадр, который отличается от опорного, и отдаёт задержку."""
            deadline = time.monotonic() + timeout
            while time.monotonic() < deadline:
                for f in reversed(frames):
                    if f["t"] < ref_t or "fp" not in f:
                        continue
                    if content_dist(ref_fp, f["fp"]) > THRESHOLD:
                        return f["t"] - ref_t
                await asyncio.sleep(0.05)
            return None

        async def measure(kind: str, mark: float, coord: tuple[float, float] | None,
                          timeout: float = 4.0) -> dict:
            """Тап/свайп + замер, через сколько изменился контент."""
            last = [f for f in frames if "fp" in f]
            ref_fp = last[-1]["fp"] if last else b""
            ref_t = time.monotonic() - t0
            started = time.monotonic()
            if kind == "swipe":
                await hid.drag(coord[0], coord[1], coord[0], coord[1] - 0.25,
                               steps=20, duration=0.4)
            else:
                await hid.tap(coord[0], coord[1])
            latency = await wait_change(ref_fp, ref_t, timeout)
            entry = {
                "mark": mark,
                "kind": kind,
                "tap_t": round(started - t0, 2),
                "latency": round(latency, 2) if latency is not None else None,
                "ref_prev": round(last[-1]["prev"], 2) if last else None,
            }
            taps.append(entry)
            print(f"  t+{mark:.0f} {kind}: смена экрана "
                  f"{'через %.2f с' % latency if latency is not None else 'НЕ наступила за %g с' % timeout}",
                  flush=True)
            return entry

        # Непрерывная съёмка стартует до запуска приложения: так видно и момент,
        # когда появился интерфейс, и что происходило между отметками.
        task = asyncio.create_task(sampler())
        await app.launch_application(BUNDLE, [], True)
        print(f"t0 — запрос на запуск отправлен; отметки {marks}", flush=True)

        for mark in marks:
            now = time.monotonic() - t0
            if mark > now:
                await asyncio.sleep(mark - now)
            print(f"t+{time.monotonic() - t0:.0f} с:", flush=True)
            if args.a11y:
                # Дерево снимается до тапов (что видно в этом состоянии) и после
                # (чем доказано, что вкладка переключилась).
                n = len(a11y_log)
                await a11y(f"a11y-{int(mark):02d}-before.txt")
                a11y_log[-1]["mark"] = mark

            await measure("images", mark, (TABS["images"], TAB_Y))
            if args.a11y:
                await a11y(f"a11y-{int(mark):02d}-images.txt")
                a11y_log[-1]["mark"] = mark
            await asyncio.sleep(0.5)

            await measure("settings", mark, (TABS["settings"], TAB_Y))
            if args.a11y:
                await a11y(f"a11y-{int(mark):02d}-settings.txt")
                a11y_log[-1]["mark"] = mark
            await asyncio.sleep(0.5)

            await measure("containers", mark, (TABS["containers"], TAB_Y))
            await asyncio.sleep(0.5)

            await measure("swipe", mark, (0.5, 0.7))

        now = time.monotonic() - t0
        if args.total > now:
            await asyncio.sleep(args.total - now)
        stop.set()
        await task

        # Итоговый экран: среда догрузилась?
        final = await capture()
        (out / "99-final.png").write_bytes(final)

    # --- артефакты --------------------------------------------------------
    rows = ["t\tend\thome\tprev"]
    for f in frames:
        if "fp" in f:
            rows.append(f"{f['t']:.2f}\t{f['d_end']:.2f}\t{f['home']:.2f}\t{f['prev']:.2f}")
    (out / "frames.tsv").write_text("\n".join(rows) + "\n", encoding="utf-8")
    for i, f in enumerate(f for f in frames if f.get("png")):
        (out / f"frame-{i:02d}.png").write_bytes(f["png"])
    (out / "taps.json").write_text(
        json.dumps({"marks": marks, "taps": taps}, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )
    (out / "a11y.json").write_text(
        json.dumps(a11y_log, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    # Доля кадров без изменений — сколько времени экран стоял столбом.
    live = [f for f in frames if "fp" in f]
    span = (live[-1]["t"] - live[0]["t"]) if len(live) > 1 else 0.0
    print(f"\nкадров {len(live)} за {span:.0f} с целиком ({len(live)/max(span,1):.1f} кадр/с)")
    for t in taps:
        print(f"t+{t['mark']:>3.0f} {t['kind']:<10} {t['latency'] if t['latency'] is not None else 'НЕ ДОШЁЛ'}")
    return 0


THRESHOLD = 1.5  # порог смены контента: шум между соседними кадрами ~0.1–0.4

if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
